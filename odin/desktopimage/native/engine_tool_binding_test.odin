#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:mem"
import "core:testing"

BINDING_CODESIGN :: "/usr/bin/codesign"
BINDING_HDIUTIL :: "/usr/bin/hdiutil"
BINDING_STORAGE :: "/Contents/MacOS/noko-storage"
BINDING_CLI :: "/Contents/MacOS/noko"
BINDING_MAIN :: "/Contents/MacOS/noko-app"
BINDING_MOUNTED_APP :: FIXTURE_MOUNT + "/Noko.app"
BINDING_STORE_REQ :: "identifier \"com.example.store\" and " + FIXTURE_REQUIREMENT
BINDING_CLI_REQ :: "identifier \"com.example.cli\" and " + FIXTURE_REQUIREMENT
BINDING_APP_REQ :: "identifier \"com.tacogips.noko.app\" and " + FIXTURE_REQUIREMENT

Binding_Call :: struct {
	step: di.Effect,
	intent: Tool_Intent,
	argv: []string,
}

BINDING_CALLS :: [?]Binding_Call{
	{.Sign_Storage, {.Sign, .Storage, false}, {BINDING_CODESIGN, "--force", "--sign", FIXTURE_SELECTOR,
		"--keychain", FIXTURE_KEYCHAIN, "--options", "runtime", "--timestamp", "--identifier", "com.example.store", FIXTURE_APP+BINDING_STORAGE}},
	{.Sign_Cli, {.Sign, .CLI, false}, {BINDING_CODESIGN, "--force", "--sign", FIXTURE_SELECTOR,
		"--keychain", FIXTURE_KEYCHAIN, "--options", "runtime", "--timestamp", "--identifier", "com.example.cli", FIXTURE_APP+BINDING_CLI}},
	{.Sign_Main, {.Sign, .Main, false}, {BINDING_CODESIGN, "--force", "--sign", FIXTURE_SELECTOR,
		"--keychain", FIXTURE_KEYCHAIN, "--options", "runtime", "--timestamp", "--identifier", "com.tacogips.noko.app", FIXTURE_APP+BINDING_MAIN}},
	{.Sign_Outer, {.Sign, .App, false}, {BINDING_CODESIGN, "--force", "--sign", FIXTURE_SELECTOR,
		"--keychain", FIXTURE_KEYCHAIN, "--options", "runtime", "--timestamp", "--identifier", "com.tacogips.noko.app",
		"--entitlements", FIXTURE_PLIST, FIXTURE_APP}},
	{.Verify_Storage, {.Verify_Signature, .Storage, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_STORE_REQ, FIXTURE_APP+BINDING_STORAGE}},
	{.Verify_Cli, {.Verify_Signature, .CLI, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_CLI_REQ, FIXTURE_APP+BINDING_CLI}},
	{.Verify_Main, {.Verify_Signature, .Main, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, FIXTURE_APP+BINDING_MAIN}},
	{.Verify_Outer, {.Verify_Signature, .App, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, FIXTURE_APP}},
	{.App_Zip, {.Zip, .App, false}, {"/usr/bin/ditto", "-c", "-k", "--keepParent", FIXTURE_APP, FIXTURE_ZIP}},
	{.App_Accept, {.Submit, .App, false}, {FIXTURE_NOTARY, "submit", FIXTURE_ZIP, "--keychain-profile", FIXTURE_PROFILE,
		"--keychain", FIXTURE_KEYCHAIN, "--wait", "--output-format", "json"}},
	{.App_Staple, {.Staple, .App, false}, {FIXTURE_STAPLER, "staple", FIXTURE_APP}},
	{.App_Ticket, {.Validate_Ticket, .App, false}, {FIXTURE_STAPLER, "validate", FIXTURE_APP}},
	{.App_Recheck, {.Verify_Signature, .Storage, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_STORE_REQ, FIXTURE_APP+BINDING_STORAGE}},
	{.App_Recheck, {.Verify_Signature, .CLI, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_CLI_REQ, FIXTURE_APP+BINDING_CLI}},
	{.App_Recheck, {.Verify_Signature, .Main, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, FIXTURE_APP+BINDING_MAIN}},
	{.App_Recheck, {.Verify_Signature, .App, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, FIXTURE_APP}},
	{.App_Assess, {.Assess, .App, false}, {"/usr/sbin/spctl", "--assess", "--type", "execute", FIXTURE_APP}},
	{.Create_Dmg, {.Create_Image, .DMG, false}, {BINDING_HDIUTIL, "create", "-volname", "Noko", "-srcfolder", FIXTURE_SOURCE, "-format", "UDZO", FIXTURE_DMG}},
	{.Sign_Dmg, {.Sign, .DMG, false}, {BINDING_CODESIGN, "--sign", FIXTURE_SELECTOR, "--keychain", FIXTURE_KEYCHAIN, "--timestamp", FIXTURE_DMG}},
	{.Verify_Dmg_Signature, {.Verify_Signature, .DMG, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", FIXTURE_REQUIREMENT, FIXTURE_DMG}},
	{.Dmg_Accept, {.Submit, .DMG, false}, {FIXTURE_NOTARY, "submit", FIXTURE_DMG, "--keychain-profile", FIXTURE_PROFILE,
		"--keychain", FIXTURE_KEYCHAIN, "--wait", "--output-format", "json"}},
	{.Dmg_Staple, {.Staple, .DMG, false}, {FIXTURE_STAPLER, "staple", FIXTURE_DMG}},
	{.Dmg_Ticket, {.Validate_Ticket, .DMG, false}, {FIXTURE_STAPLER, "validate", FIXTURE_DMG}},
	{.Dmg_Recheck, {.Verify_Signature, .DMG, false}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", FIXTURE_REQUIREMENT, FIXTURE_DMG}},
	{.Dmg_Assess, {.Assess, .DMG, false}, {"/usr/sbin/spctl", "--assess", "--type", "open", "--context", "context:primary-signature", FIXTURE_DMG}},
	{.Verify_Image, {.Verify_Image, .DMG, false}, {BINDING_HDIUTIL, "verify", FIXTURE_DMG}},
	{.Attach_Production, {.Attach, .DMG, false}, {BINDING_HDIUTIL, "attach", "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", FIXTURE_MOUNT, FIXTURE_DMG}},
	{.Observe_Production, {.Verify_Signature, .Storage, true}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_STORE_REQ, BINDING_MOUNTED_APP+BINDING_STORAGE}},
	{.Observe_Production, {.Verify_Signature, .CLI, true}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_CLI_REQ, BINDING_MOUNTED_APP+BINDING_CLI}},
	{.Observe_Production, {.Verify_Signature, .Main, true}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, BINDING_MOUNTED_APP+BINDING_MAIN}},
	{.Observe_Production, {.Verify_Signature, .App, true}, {BINDING_CODESIGN, "--verify", "--strict", "--verbose=2", "-R", BINDING_APP_REQ, BINDING_MOUNTED_APP}},
	{.Observe_Production, {.Validate_Ticket, .App, true}, {FIXTURE_STAPLER, "validate", BINDING_MOUNTED_APP}},
	{.Observe_Production, {.Assess, .App, true}, {"/usr/sbin/spctl", "--assess", "--type", "execute", BINDING_MOUNTED_APP}},
	{.Detach_Production, {.Detach, .DMG, false}, {BINDING_HDIUTIL, "detach", "/dev/disk77"}},
}

Binding_Mutation :: enum {
	None, Invocation, Attempt, Scope, Policy, Request, Version, Signing_Text, Network, Grant_Deadline,
	Action, Target, Mounted, Tool, Executable_Path, Executable_ID, Executable_Digest,
	Keychain_Path, Keychain_Selector, Keychain_Profile, Keychain_Team, Keychain_ID, Keychain_Leaf, Keychain_Policy,
	Subject_Path, Subject_ID, Subject_Digest, Entitlements_Path, Entitlements_ID, Entitlements_Digest,
	Prior_App, Mountpoint, Mountpoint_ID, Attachment_Image, Attachment_Mountpoint, Attachment_Device,
	Attachment_Volume, Attachment_ID, Start_After, Deadline, Network_Allowed,
	Word, Word_Header, Word_Count, Unused_Word, Mounted_Arg, Requirement, Requirement_Length, Requirement_Tail,
	Resolved_Target, Target_Length, Target_Tail,
	Return_Invocation, Return_Attempt, Return_Request, Return_Scope, Return_Action, Return_Target, Return_Mounted,
}

binding_flip_byte :: proc(s: string) {
	assert(len(s) > 0)
	raw_data(s)[0] ~= 1
}

binding_mutate :: proc(m: Binding_Mutation, inv: ^Tool_Invocation, e: ^Tool_Execution) {
	switch m {
	case .None:
	case .Invocation: inv.id[0] ~= 1
	case .Attempt: inv.authority.attempt[0] ~= 1
	case .Scope: inv.authority.scope = .Candidate
	case .Policy: inv.authority.policy_digest[0] ~= 1
	case .Request: inv.authority.request_digest[0] ~= 1
	case .Version: binding_flip_byte(inv.authority.version)
	case .Signing_Text: binding_flip_byte(inv.authority.signing_text)
	case .Network: inv.authority.network = {}
	case .Grant_Deadline: inv.authority.deadline += 1
	case .Action: inv.intent.action = .Invalid
	case .Target: inv.intent.target = .Invalid
	case .Mounted: inv.intent.mounted = !inv.intent.mounted
	case .Tool: inv.tool = .Invalid
	case .Executable_Path: binding_flip_byte(inv.executable.path)
	case .Executable_ID: inv.executable.id.inode += 1
	case .Executable_Digest: inv.executable.digest[0] ~= 1
	case .Keychain_Path: binding_flip_byte(inv.keychain.keychain_path)
	case .Keychain_Selector: binding_flip_byte(inv.keychain.selector)
	case .Keychain_Profile: binding_flip_byte(inv.keychain.profile)
	case .Keychain_Team: binding_flip_byte(inv.keychain.team)
	case .Keychain_ID: inv.keychain.keychain_id.inode += 1
	case .Keychain_Leaf: inv.keychain.leaf[0] ~= 1
	case .Keychain_Policy: inv.keychain.policy_digest[0] ~= 1
	case .Subject_Path: binding_flip_byte(inv.subject.path)
	case .Subject_ID: inv.subject.id.inode += 1
	case .Subject_Digest: inv.subject.digest[0] ~= 1
	case .Entitlements_Path: binding_flip_byte(inv.entitlements.path)
	case .Entitlements_ID: inv.entitlements.id.inode += 1
	case .Entitlements_Digest: inv.entitlements.digest[0] ~= 1
	case .Prior_App: inv.prior_app.reply.id[0] ~= 1
	case .Mountpoint: binding_flip_byte(inv.mountpoint)
	case .Mountpoint_ID: inv.mountpoint_id.inode += 1
	case .Attachment_Image: binding_flip_byte(inv.attachment.image.path)
	case .Attachment_Mountpoint: binding_flip_byte(inv.attachment.mountpoint)
	case .Attachment_Device: binding_flip_byte(inv.attachment.device)
	case .Attachment_Volume: binding_flip_byte(inv.attachment.volume_device)
	case .Attachment_ID: inv.attachment.invocation[0] ~= 1
	case .Start_After: inv.start_after += 1
	case .Deadline: inv.deadline += 1
	case .Network_Allowed: inv.network_allowed = !inv.network_allowed
	case .Word: binding_flip_byte(inv.words[1])
	case .Word_Header: inv.words[1] = "--bad"
	case .Word_Count: inv.word_count = max(int)
	case .Unused_Word: inv.words[MAX_TOOL_WORDS-1] = "unexpected"
	case .Mounted_Arg: binding_flip_byte(inv.words[inv.word_count-1])
	case .Requirement: inv.requirement[0] ~= 1
	case .Requirement_Length: inv.requirement_len = -1
	case .Requirement_Tail: inv.requirement[len(inv.requirement)-1] = 1
	case .Resolved_Target: inv.target_storage[0] ~= 1
	case .Target_Length: inv.target_len = max(int)
	case .Target_Tail: inv.target_storage[len(inv.target_storage)-1] = 1
	case .Return_Invocation: e.invocation[0] ~= 1
	case .Return_Attempt: e.attempt[0] ~= 1
	case .Return_Request: e.request_digest[0] ~= 1
	case .Return_Scope: e.scope = .Copy
	case .Return_Action: e.intent.action = .Invalid
	case .Return_Target: e.intent.target = .Invalid
	case .Return_Mounted: e.intent.mounted = !e.intent.mounted
	}
}

Binding_Fault :: enum {
	None, Preflight, Reuse_Invocation, No_Start, Wrong_No_Start, Dirty_No_Start, Exit, Lost_Reap, Stale_Start, Stale_Input,
	Bad_JSON, Bad_Plist, Reuse_Notary, Late_Refusal, Late_Measurement, Callback, Conflicting_Exit,
}

Binding_Test :: struct {
	fixture: Engine_Test,
	t: ^testing.T,
	index: int,
	mutation: Binding_Mutation,
	fault: Binding_Fault,
	outcome: Engine_Outcome,
}
#assert(offset_of(Binding_Test, fixture) == 0)

binding_preflight :: proc(data: rawptr, b: Engine_Boundary, want: Engine_Tool_Request) -> (Tool_Preflight, Engine_Outcome) {
	s := cast(^Binding_Test)data
	pre, o := engine_test_preflight(data, b, want)
	if s.fixture.trace_count == s.index {
		if s.fault == .Preflight do return {}, s.outcome
		if s.fault == .Reuse_Invocation do pre.invocation_id = {0 = 1}
	}
	return pre, o
}

binding_current :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := cast(^Binding_Test)data
	if s.fault == .Late_Refusal && s.fixture.trace_count == s.index+1 do return {}, 0, s.outcome
	return engine_test_current(data, b)
}

binding_measure :: proc(data: rawptr, b: Engine_Boundary, kind: Engine_Measure_Kind, path: string) -> (Engine_File, Engine_Outcome) {
	s := cast(^Binding_Test)data
	f, o := engine_test_measure(data, b, kind, path)
	if s.fault == .Late_Measurement && s.fixture.trace_count == s.index+1 do f.id.inode += 1
	return f, o
}

binding_no_start :: proc(s: ^Binding_Test, inv: ^Tool_Invocation) -> Tool_Execution {
	s.fixture.trace[s.fixture.trace_count] = inv.intent
	s.fixture.trace_count += 1
	a := s.fixture.tools.authority
	return {
		attempt = a.attempt, invocation = inv.id, request_digest = a.request_digest,
		scope = a.scope, intent = inv.intent, state = .Not_Started, cleanup_clean = s.fault != .Dirty_No_Start,
	}
}

binding_execute :: proc(data: rawptr, b: Engine_Boundary, inv: ^Tool_Invocation) -> (Tool_Execution, Tool_Observation, Engine_Outcome) {
	s := cast(^Binding_Test)data
	i := s.fixture.trace_count
	calls := BINDING_CALLS
	if !testing.expect(s.t, i < len(calls)) do return {}, {}, engine_refuse(.Bounds)
	expected := calls[i]
	testing.expect_value(s.t, b, Engine_Boundary{s.fixture.input.grant, expected.step})
	testing.expect_value(s.t, inv.intent, expected.intent)
	testing.expect_value(s.t, inv.id, dd.ID{0 = u8(i+1)})
	expect_vector(s.t, inv, expected.argv)
	if i == s.index && (s.fault == .No_Start || s.fault == .Wrong_No_Start || s.fault == .Dirty_No_Start) {
		e := binding_no_start(s, inv)
		if s.fault == .Wrong_No_Start do e.invocation[0] ~= 1
		binding_mutate(s.mutation, inv, &e)
		return e, {}, s.outcome
	}
	e, observed, o := engine_test_execute(data, b, inv)
	if i != s.index do return e, observed, o
	binding_mutate(s.mutation, inv, &e)
	switch s.fault {
	case .None, .Preflight, .Reuse_Invocation, .Late_Refusal, .Late_Measurement, .No_Start, .Wrong_No_Start, .Dirty_No_Start:
	case .Exit: e.exit_code = 19
	case .Lost_Reap: e.reaped = false
	case .Stale_Start: e.started = inv.start_after-1
	case .Stale_Input: observed.submission.after.id.inode += 1
	case .Bad_JSON: e.stdout = transmute([]u8)string("{\"status\":")
	case .Bad_Plist: e.stdout = transmute([]u8)string("<plist>")
	case .Reuse_Notary: e.stdout = transmute([]u8)string(FAKE_APP_JSON)
	case .Conflicting_Exit:
		e.finished = inv.deadline
		e.stderr_overflow, e.cleanup_clean = true, false
		return e, observed, s.outcome
	case .Callback: return e, observed, s.outcome
	}
	return e, observed, o
}

binding_run :: proc(s: ^Binding_Test) -> Engine_Result {
	engine_test_init(&s.fixture, context.allocator)
	fx := engine_test_effects(&s.fixture)
	fx.preflight, fx.execute, fx.current, fx.measure = binding_preflight, binding_execute, binding_current, binding_measure
	return engine_produce(&s.fixture.input, &fx)
}

binding_stopped :: proc(s: ^Binding_Test, r: Engine_Result, expected: Engine_Outcome, tool: Tool_Error, count: int) {
	calls := BINDING_CALLS
	step := calls[s.index].step
	phase := di.Phase.Recovery if expected.status == .Unknown else .Refused if expected.status == .Refused else .Failed
	testing.expectf(s.t, r.outcome == expected && r.tool == tool,
		"%v / %v at %v returned %v, %v, expected %v, %v", s.mutation, s.fault, step, r.outcome, r.tool, expected, tool)
	testing.expect_value(s.t, r.row.s.phase, phase)
	testing.expect_value(s.t, r.row.s.progress.stopped_at, step)
	testing.expect_value(s.t, r.row.s.progress.last, di.Effect(u8(step)-1))
	testing.expect_value(s.t, r.row.s.progress.cut, r.row.s.progress.count)
	testing.expect_value(s.t, r.row.requested, .None)
	testing.expect_value(s.t, s.fixture.trace_count, count)
	testing.expect_value(s.t, s.fixture.cleanups, 1)
	testing.expect_value(s.t, s.fixture.cleanup_request.boundary, Engine_Boundary{s.fixture.input.grant, step})
	testing.expect_value(s.t, r.row.s.cleanup, di.Cleanup.Contained if phase == .Recovery && s.fixture.cleanup_failure == {} else
		.Pending if phase == .Recovery else .None)
	testing.expect_value(s.t, r.produced, Engine_Produced{})
	testing.expect_value(s.t, r.receipt, Engine_Receipt{})
	testing.expect_value(s.t, s.fixture.cleanup_request.submission_dispatches, r.submission_dispatches)
	testing.expect_value(s.t, s.fixture.cleanup_request.submissions, r.submissions)
	testing.expect_value(s.t, s.fixture.cleanup_request.notary_ids, r.notary_ids)
}

binding_dispatch :: proc(slot: int) -> Engine_Submission_Dispatch {
	if slot == 0 do return {{0 = 10}, .App_Zip, {10, {0 = 60}}}
	return {{0 = 21}, .DMG, {102, {0 = 62}}}
}

binding_receipt :: proc(slot: int) -> Submission_Receipt {
	dispatch := binding_dispatch(slot)
	return {{0 = 1}, dispatch.invocation, {0 = 3}, dispatch.kind, dispatch.input.digest,
		{FAKE_APP_UUID if slot == 0 else FAKE_DMG_UUID, .Accepted}}
}

@(test)
native_engine_binding_preserves_production_vectors_and_distinct_submissions :: proc(t: ^testing.T) {
	s := Binding_Test{t = t, index = -1}
	r := binding_run(&s)
	testing.expect_value(t, r.outcome, engine_ok())
	testing.expect_value(t, r.row.s.progress.last, di.Effect.Candidate_Close)
	testing.expect_value(t, s.fixture.trace_count, len(BINDING_CALLS))
	testing.expect_value(t, s.fixture.cleanups, 0)
	testing.expect_value(t, r.submission_dispatches, [2]Engine_Submission_Dispatch{binding_dispatch(0), binding_dispatch(1)})
	testing.expect_value(t, r.submissions, [2]Submission_Receipt{binding_receipt(0), binding_receipt(1)})
	testing.expect_value(t, r.notary_ids, [2]dd.ID{FAKE_APP_UUID, FAKE_DMG_UUID})
	testing.expect_value(t, r.receipt, Engine_Receipt{})
}

@(test)
native_engine_binding_refuses_mutated_invocations_and_return_bindings :: proc(t: ^testing.T) {
	for mutation in Binding_Mutation {
		if mutation == .None do continue
		index := 0
		#partial switch mutation {
		case .Entitlements_Path, .Entitlements_ID, .Entitlements_Digest: index = 3
		case .Requirement, .Requirement_Length, .Requirement_Tail: index = 4
		case .Subject_Path, .Subject_ID, .Subject_Digest: index = 9
		case .Prior_App: index = 20
		case .Mountpoint, .Mountpoint_ID: index = 26
		case .Mounted_Arg: index = 30
		case .Attachment_Image, .Attachment_Mountpoint, .Attachment_Device, .Attachment_Volume, .Attachment_ID: index = 33
		}
		s := Binding_Test{t = t, index = index, mutation = mutation}
		r := binding_run(&s)
		binding_stopped(&s, r, {.Unknown, .Identity, .None}, .Identity, index+1)
		if index == 9 {
			testing.expect_value(t, r.submission_dispatches[0], binding_dispatch(0))
			testing.expect_value(t, r.submissions[0], Submission_Receipt{})
			testing.expect_value(t, r.notary_ids[0], dd.ID{})
		}
		if index == 20 {
			testing.expect_value(t, r.submission_dispatches[1], binding_dispatch(1))
			testing.expect_value(t, r.submissions, [2]Submission_Receipt{binding_receipt(0), {}})
		}
		if index == 26 {
			c := s.fixture.cleanup_request
			testing.expect_value(t, c.attach_invocation, dd.ID{0 = 27})
			testing.expect_value(t, c.attach_subject, Named_Pin{FIXTURE_DMG, {9, 121}, {0 = 63}})
			testing.expect_value(t, c.mountpoint_id, dd.Root_ID{9, 20})
			testing.expect_value(t, c.attachment, Attachment{})
		}
		if index == 33 {
			a := s.fixture.cleanup_request.attachment
			testing.expect_value(t, a.image, Named_Pin{FIXTURE_DMG, {9, 121}, {0 = 63}})
			testing.expect_value(t, a.mountpoint, FIXTURE_MOUNT)
			testing.expect_value(t, a.device, "/dev/disk77")
			testing.expect_value(t, a.volume_device, "/dev/disk77s2")
			testing.expect_value(t, a.invocation, dd.ID{0 = 27})
		}
	}
}

@(test)
native_engine_binding_keeps_callback_errors_and_interpretation_precedence :: proc(t: ^testing.T) {
	for fault in ([?]Binding_Fault{.Preflight, .Reuse_Invocation, .No_Start, .Wrong_No_Start}) {
		s := Binding_Test{t = t, index = 9, fault = fault, outcome = engine_refuse(.Cancelled)}
		r := binding_run(&s)
		start_callback := fault == .No_Start || fault == .Wrong_No_Start
		expected := Engine_Outcome{
			.Unknown if fault == .Wrong_No_Start else .Refused,
			.Identity if fault == .Reuse_Invocation else .Cancelled, .None,
		}
		binding_stopped(&s, r, expected, .Invalid, 10 if start_callback else 9)
		testing.expect_value(t, r.submission_dispatches[0], binding_dispatch(0) if start_callback else {})
		testing.expect_value(t, r.notary_ids, [2]dd.ID{})
		testing.expect_value(t, r.submissions, [2]Submission_Receipt{})
	}
	for primary in ([?]dd.Error{.Bounds, .Authority, .Identity, .Stale, .Cancelled, .Timeout, .Recovery_Required, .None}) {
		for cleanup in ([?]dd.Error{.None, .Busy, .Recovery_Required}) {
			// A callback reports the first cause even if interpretation of the
			// eventual child result would give deadline or reap failure.
			s := Binding_Test{t = t, index = 9, fault = .Conflicting_Exit, outcome = {.Failed, primary, cleanup}}
			if primary == .None && cleanup == .None do continue
			s.fixture.cleanup_failure = {.Failed, .Timeout, .IO}
			r := binding_run(&s)
			binding_stopped(&s, r, {.Unknown, .IO if primary == .None else primary, .IO if cleanup == .None else cleanup}, .Invalid, 10)
			testing.expect_value(t, r.submission_dispatches[0], binding_dispatch(0))
			testing.expect_value(t, r.submissions[0], Submission_Receipt{})
			testing.expect_value(t, r.notary_ids[0], FAKE_APP_UUID)
			testing.expect_value(t, r.row.s.reconciliation.submission, di.Effect.App_Accept)
		}
	}
	for c in ([?]struct {fault: Binding_Fault, primary: dd.Error, tool: Tool_Error, status: Engine_Status}{
		{.Exit, .IO, .Failed, .Failed},
		{.Lost_Reap, .Recovery_Required, .Recovery_Required, .Unknown},
		{.Stale_Start, .Identity, .Identity, .Failed},
	}) {
		s := Binding_Test{t = t, index = 0, fault = c.fault}
		r := binding_run(&s)
		binding_stopped(&s, r, {c.status, c.primary, .None}, c.tool, 1)
	}
	s := Binding_Test{t = t, index = 0, mutation = .Word, fault = .Callback, outcome = {.Failed, .Timeout, .Busy}}
	r := binding_run(&s)
	binding_stopped(&s, r, {.Unknown, .Timeout, .Busy}, .Invalid, 1)
}

@(test)
native_engine_binding_preserves_evidence_in_both_submission_slots :: proc(t: ^testing.T) {
	for slot in 0..<2 {
		index := 9 if slot == 0 else 20
		mismatch := Binding_Test{t = t, index = index, mutation = .Return_Invocation}
		unbound := binding_run(&mismatch)
		binding_stopped(&mismatch, unbound, {.Unknown, .Identity, .None}, .Identity, index+1)
		testing.expect_value(t, unbound.submission_dispatches[slot], binding_dispatch(slot))
		testing.expect_value(t, unbound.submissions[slot], Submission_Receipt{})
		testing.expect_value(t, unbound.notary_ids[slot], dd.ID{})
		for c in ([?]struct {fault: Binding_Fault, primary: dd.Error, tool: Tool_Error, hint: bool, accepted: bool}{
			{.Bad_JSON, .Record, .Malformed, false, false},
			{.Stale_Input, .Identity, .Identity, true, false},
			{.Callback, .Cancelled, .Invalid, true, false},
			{.Late_Refusal, .Cancelled, .Invalid, true, true},
			{.Late_Measurement, .Stale, .Invalid, true, true},
			{.Reuse_Notary, .Identity, .Recycled, true, false},
		}) {
			if slot == 0 && c.fault == .Reuse_Notary do continue
			s := Binding_Test{t = t, index = index, fault = c.fault, outcome = engine_refuse(.Cancelled)}
			r := binding_run(&s)
			binding_stopped(&s, r, {.Unknown, c.primary, .None}, c.tool, index+1)
			want_dispatch: [2]Engine_Submission_Dispatch
			want_receipt: [2]Submission_Receipt
			want_hint: [2]dd.ID
			if slot == 1 {
				want_dispatch[0], want_receipt[0], want_hint[0] = binding_dispatch(0), binding_receipt(0), FAKE_APP_UUID
			}
			want_dispatch[slot] = binding_dispatch(slot)
			if c.accepted do want_receipt[slot] = binding_receipt(slot)
			if c.hint do want_hint[slot] = FAKE_APP_UUID if slot == 0 || c.fault == .Reuse_Notary else FAKE_DMG_UUID
			testing.expect_value(t, r.submission_dispatches, want_dispatch)
			testing.expect_value(t, r.submissions, want_receipt)
			testing.expect_value(t, r.notary_ids, want_hint)
			testing.expect_value(t, r.row.s.reconciliation.submission, di.Effect.App_Accept if slot == 0 else .Dmg_Accept)
			hint_class := di.Submission_ID.None
			if c.hint do hint_class = .A if slot == 0 || c.fault == .Reuse_Notary else .B
			testing.expect_value(t, r.row.s.reconciliation.id, hint_class)
		}
	}
	s := Binding_Test{t = t, index = 26, fault = .Bad_Plist}
	r := binding_run(&s)
	binding_stopped(&s, r, {.Unknown, .Record, .None}, .Malformed, 27)
	testing.expect_value(t, s.fixture.cleanup_request.attach_invocation, dd.ID{0 = 27})
	testing.expect_value(t, s.fixture.cleanup_request.attachment, Attachment{})
}

@(test)
native_engine_binding_attach_pending_custody_needs_bound_no_start :: proc(t: ^testing.T) {
	for fault in ([?]Binding_Fault{.No_Start, .Wrong_No_Start, .Dirty_No_Start, .Late_Refusal}) {
		s := Binding_Test{t = t, index = 26, fault = fault, outcome = engine_refuse(.Cancelled)}
		r := binding_run(&s)
		// The existing model conservatively projects refused Attach to Recovery
		// even when the callback proves the operation never started.
		binding_stopped(&s, r, {.Unknown, .Cancelled, .None}, .Invalid, 27)
		c := s.fixture.cleanup_request
		testing.expect_value(t, c.attach_invocation, dd.ID{} if fault == .No_Start else {0 = 27})
		testing.expect_value(t, c.attach_subject, Named_Pin{} if fault == .No_Start else {FIXTURE_DMG, {9, 121}, {0 = 63}})
		testing.expect_value(t, c.mountpoint_id, dd.Root_ID{} if fault == .No_Start else {9, 20})
		testing.expect_value(t, c.attachment.invocation, dd.ID{0 = 27} if fault == .Late_Refusal else {})
		testing.expect_value(t, s.fixture.cleanup_was_mounted, fault == .Late_Refusal)
	}
}

@(test)
native_engine_binding_mutation_invalidates_no_start_proof :: proc(t: ^testing.T) {
	for index in ([?]int{0, 9, 20, 26, 33}) {
		for refused in ([?]bool{false, true}) {
			s := Binding_Test{
				t = t, index = index, mutation = .Word, fault = .No_Start,
				outcome = engine_refuse(.Cancelled) if refused else engine_ok(),
			}
			r := binding_run(&s)
			binding_stopped(&s, r, {.Unknown, .Cancelled if refused else .Identity, .None},
				.Invalid if refused else .Identity, index+1)

			dispatches: [2]Engine_Submission_Dispatch
			receipts: [2]Submission_Receipt
			hints: [2]dd.ID
			if index >= 9 do dispatches[0] = binding_dispatch(0)
			if index >= 20 {
				dispatches[1] = binding_dispatch(1)
				receipts[0], hints[0] = binding_receipt(0), FAKE_APP_UUID
			}
			if index > 20 do receipts[1], hints[1] = binding_receipt(1), FAKE_DMG_UUID
			testing.expect_value(t, r.submission_dispatches, dispatches)
			testing.expect_value(t, r.submissions, receipts)
			testing.expect_value(t, r.notary_ids, hints)
			if index == 9 || index == 20 {
				testing.expect_value(t, r.row.s.reconciliation.submission, di.Effect.App_Accept if index == 9 else .Dmg_Accept)
				testing.expect_value(t, r.row.s.reconciliation.id, di.Submission_ID.None)
			}
			if index >= 26 {
				c := s.fixture.cleanup_request
				testing.expect_value(t, c.attach_invocation, dd.ID{0 = 27})
				testing.expect_value(t, c.attach_subject, Named_Pin{FIXTURE_DMG, {9, 121}, {0 = 63}})
				testing.expect_value(t, c.mountpoint_id, dd.Root_ID{9, 20})
				testing.expect_value(t, c.attachment.invocation, dd.ID{0 = 27} if index == 33 else {})
				testing.expect_value(t, s.fixture.cleanup_was_mounted, index == 33)
			}
		}
	}
}

@(test)
native_engine_binding_copy_allocation_failure_stops_before_execute :: proc(t: ^testing.T) {
	s := Binding_Test{t = t, index = 0}
	engine_test_init(&s.fixture, context.allocator)
	fx := engine_test_effects(&s.fixture)
	fx.execute = binding_execute
	s.fixture.input.allocator = {engine_fail_alloc, nil}
	r := engine_produce(&s.fixture.input, &fx)
	binding_stopped(&s, r, engine_refuse(.Allocation), .Invalid, 0)
	testing.expect_value(t, s.fixture.invocation, 1)
	testing.expect_value(t, r.submission_dispatches, [2]Engine_Submission_Dispatch{})
}

@(test)
native_engine_binding_uses_explicit_allocator_with_ambient_forbidden :: proc(t: ^testing.T) {
	f: Engine_Test
	engine_test_init(&f, context.allocator)
	fx := engine_test_effects(&f)
	p: Engine_Result
	{
		context.allocator = mem.panic_allocator()
		p = engine_produce(&f.input, &fx)
	}
	if !testing.expect_value(t, p.outcome, engine_ok()) do return
	f.produced = p.produced
	engine_test_next(&f, .Verify, .Candidate)
	v: Engine_Result
	{
		context.allocator = mem.panic_allocator()
		v = engine_verify(&f.input, &fx, f.produced)
	}
	if !testing.expect_value(t, v.outcome, engine_ok()) do return
	f.verified = v.verified
	engine_test_next(&f, .Handoff, .Copy)
	h: Engine_Result
	{
		context.allocator = mem.panic_allocator()
		h = engine_handoff(&f.input, &fx, f.verified, f.approval)
	}
	testing.expect_value(t, h.outcome, engine_ok())
	testing.expect_value(t, h.row.s.progress.last, di.Effect.Durable_Reopen)
	testing.expect_value(t, f.moves, 1)
}

@(test)
native_engine_binding_keeps_handoff_boundary_leaf_private :: proc(t: ^testing.T) {
	cases := [?]struct {fault: Binding_Fault, outcome: Engine_Outcome}{
		{.None, engine_ok()},
		{.No_Start, engine_ok()},
		{.No_Start, engine_refuse(.Cancelled)},
	}
	for c in cases {
		s := Binding_Test{fault = c.fault, outcome = c.outcome}
		f := &s.fixture
		engine_test_init(f, context.allocator)
		fx := engine_test_effects(f)
		if !engine_test_verified(t, f, &fx) do return
		engine_test_next(f, .Handoff, .Copy)
		leaf: [len("handoff")]u8
		copy(leaf[:], "handoff")
		f.input.grant.destination.leaf = string(leaf[:])
		f.approval.binding.destination = f.input.grant.destination
		fx.execute = proc(data: rawptr, b: Engine_Boundary, inv: ^Tool_Invocation) -> (Tool_Execution, Tool_Observation, Engine_Outcome) {
			state := cast(^Binding_Test)data
			if state.fault == .No_Start {
				e := binding_no_start(state, inv)
				binding_flip_byte(b.grant.destination.leaf)
				return e, {}, state.outcome
			}
			e, observed, o := engine_test_execute(data, b, inv)
			binding_flip_byte(b.grant.destination.leaf)
			return e, observed, o
		}
		count := f.trace_count
		r := engine_handoff(&f.input, &fx, f.verified, f.approval)
		refused := c.outcome.status == .Refused
		testing.expect_value(t, string(leaf[:]), "handoff")
		testing.expect_value(t, r.outcome, Engine_Outcome{.Unknown, .Cancelled if refused else .Identity, .None})
		testing.expect_value(t, r.tool, Tool_Error.Invalid if refused else .Identity)
		testing.expect_value(t, r.row.s.progress.last, di.Effect.Copy_Records)
		testing.expect_value(t, r.row.s.progress.stopped_at, di.Effect.Copy_Image)
		testing.expect_value(t, r.row.s.phase, di.Phase.Recovery)
		testing.expect_value(t, r.row.s.cleanup, di.Cleanup.Contained)
		testing.expect_value(t, f.trace_count, count+1)
		testing.expect_value(t, f.trace[count], Tool_Intent{.Validate_Ticket, .DMG, false})
		testing.expect_value(t, f.cleanup_request.boundary.grant.destination.leaf, "handoff")
		testing.expect_value(t, f.moves, 0)
		testing.expect_value(t, r.moved, Engine_Moved{})
		testing.expect_value(t, r.receipt, Engine_Receipt{})
	}
}
