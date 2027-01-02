#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:strings"

@(private)
Engine_Run :: struct {
	input: ^Engine_Input,
	fx: ^Engine_Effects,
	machine: di.Machine,
	result: Engine_Result,
	boundary: Engine_Boundary,
	clock: u64,
	tool_authority: Tool_Authority,
	set: Engine_Set,
	image, zip: Engine_File,
	attachment: Attachment,
	verified_mount: Verified_Mount,
	attach_invocation: dd.ID,
	attach_subject: Named_Pin,
	mountpoint_id: dd.Root_ID,
	invocations: [96]dd.ID,
	invocation_count: int,
	move_attempted: bool,
	occupied: bool,
	app_root: dd.Root_ID,
}

@(private)
engine_ok :: proc() -> Engine_Outcome { return {status = .Complete} }

@(private)
engine_refuse :: proc(err: dd.Error) -> Engine_Outcome { return {.Refused, err, .None} }

@(private)
engine_bad :: proc(o: Engine_Outcome) -> bool {
	return o != (Engine_Outcome{status = .Complete})
}

@(private)
engine_normalize :: proc(o: Engine_Outcome) -> Engine_Outcome {
	if !engine_bad(o) do return o
	if o.status < .Refused || o.status > .Unknown do return {.Unknown, .Invalid, o.cleanup}
	if o.primary == .None {
		return {o.status, .IO, o.cleanup}
	}
	return o
}

@(private)
engine_leaf :: proc(leaf: string) -> bool {
	if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." do return false
	for c in transmute([]u8)leaf {
		if c < ' ' || c == '/' || c == 127 do return false
	}
	return true
}

@(private)
engine_grant_valid :: proc(g: Engine_Grant, op: Engine_Operation, a: ^di.Manifest_Authority) -> bool {
	return g.operation == op && (op == .Produce || op == .Verify || op == .Handoff) &&
		g.namespace == a.request.namespace && g.attempt == a.request.attempt &&
		g.request == a.request.request && g.policy == a.request.policy &&
		g.nonce != {} && g.caller != {} && g.run != {} && g.deadline != 0 && root_pin_valid(g.parent) &&
		g.network - Network_Permissions{.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG, .Validate, .Assess} == {} &&
		(g.manifest != {}) == (op != .Produce) && (g.review != {}) == (op == .Handoff) &&
		(g.destination == {} if op != .Handoff else
			g.destination.parent == g.parent && engine_leaf(g.destination.leaf)) &&
		(g.workspace == {} && g.metadata_owner == {} if op != .Produce else
			root_pin_valid(g.workspace) && root_pin_valid(g.metadata_owner) &&
			g.workspace != g.metadata_owner && g.workspace != g.parent && g.metadata_owner != g.parent) &&
		({.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG} <= g.network if op == .Produce else
			g.network - Network_Permissions{.Validate, .Assess} == {})
}

@(private)
engine_input :: proc(input: ^Engine_Input, op: Engine_Operation) -> (Tool_Authority, Engine_Outcome) {
	if input == nil || input.authority == nil || input.stage == nil || input.policy == nil ||
	   input.allocator.procedure == nil { return {}, engine_refuse(.Invalid) }
	if err := di.validate_manifest_authority(input.authority, input.stage); err != .None {
		return {}, engine_refuse(err)
	}
	if !engine_stage_valid(input.stage) do return {}, engine_refuse(.Membership)
	g, p := input.grant, &input.authority.policy
	if !engine_grant_valid(g, op, input.authority) do return {}, engine_refuse(.Authority)
	scope := Tool_Scope.Production if op == .Produce else (Tool_Scope.Candidate if op == .Verify else Tool_Scope.Copy)
	a := Tool_Authority{g.attempt, scope, g.policy, g.request, input.authority.request.version,
		input.signing_text, g.network, g.deadline}
	if validate_tool_policy(input.policy, a) != .None || p.team != input.policy.signing.team ||
	   p.leaf != input.policy.signing.leaf || p.identifiers[.Storage] != input.policy.storage_id ||
	   p.identifiers[.CLI] != input.policy.cli_id {
		return {}, engine_refuse(.Authority)
	}
	paths := input.paths
	if !dmg_name_matches(paths.dmg, a.version) ||
	   !tool_child(paths.dmg, paths.dmg[:strings.last_index_byte(paths.dmg, '/')], input.asset) ||
	   !tool_path_valid(paths.mountpoint) || len(paths.mountpoint) > MAX_TOOL_PATH-len("/" + dd.BUNDLE_NAME) ||
	   !tool_distinct(paths.mountpoint, paths.dmg) {
		return {}, engine_refuse(.Identity)
	}
	if op == .Produce {
		if !tool_path_valid(paths.source) || !tool_path_valid(paths.app) || !tool_child(paths.app, paths.source, dd.BUNDLE_NAME) ||
		   !tool_distinct(paths.mountpoint, paths.source) || !zip_path_valid(paths) ||
		   !tool_path_valid(paths.entitlements) || !tool_distinct(paths.entitlements, paths.source) ||
		   !tool_distinct(paths.entitlements, paths.dmg) || !tool_distinct(paths.entitlements, paths.zip) ||
		   !tool_distinct(paths.entitlements, paths.mountpoint) || !tool_distinct(paths.zip, paths.dmg) ||
		   !tool_distinct(paths.zip, paths.mountpoint) || !tool_distinct(paths.source, paths.dmg) ||
		   paths.source[:strings.last_index_byte(paths.source, '/')] != paths.dmg[:strings.last_index_byte(paths.dmg, '/')] {
			return {}, engine_refuse(.Identity)
		}
	}
	return a, engine_ok()
}

// Only a checked native observation reaches this finite projection. Earlier
// effects in a fresh process are projected from externally retained issuance;
// advancing them here never consumes old grants or dispatches old effects.
@(private)
engine_class :: proc(effect: di.Effect) -> di.Outcome {
	o := di.Outcome{completion = .Clean, observed = .Good}
	#partial switch effect {
	case .Produce_Grant: o.observed, o.binding = .A, .Approved_Effects
	case .Build_Argv: o.observed, o.binding = .A, .Reviewed_Build
	case .Creation_Pins: o.observed, o.binding = .A, .Sealed_Pins
	case .Source_Custody: o.observed, o.binding = .A, .Held_Custody
	case .Explicit_Keychain: o.observed, o.binding = .A, .Pinned_Keychain
	case .Darwin_Stage, .Source_Recheck, .Private_Copy: o.observed, o.binding = .A, .Stage_Bytes
	case .Sign_Storage, .Sign_Cli, .Sign_Main, .Sign_Outer, .Sign_Dmg: o.explicit_keychain = true
	case .App_Zip: o.observed, o.binding = .Archived_Zip, .Signed_App
	case .App_Accept: o.observed, o.binding, o.explicit_keychain = .A, .Archived_Zip, true
	case .App_Staple: o.observed, o.binding = .Stapled_App, .Signed_App
	case .App_Ticket, .App_Recheck, .App_Assess: o.observed = .Stapled_App
	case .Freeze_App: o.observed, o.binding = .Frozen_App_A, .Stapled_App
	case .Verify_Dmg_Signature: o.observed = .Signed_Image
	case .Dmg_Accept: o.observed, o.binding, o.explicit_keychain = .B, .Signed_Image, true
	case .Dmg_Staple: o.observed, o.binding = .Stapled_Image_A, .Signed_Image
	case .Dmg_Ticket, .Dmg_Recheck, .Dmg_Assess, .Verify_Image, .Measure_Final,
	     .Candidate_Image, .Copy_Image, .Parent_Sync: o.observed = .Stapled_Image_A
	case .Attach_Production, .Attach_Candidate, .Attach_Copy: o.observed, o.binding = .Stapled_Image_A, .Good
	case .Observe_Production, .Observe_Candidate, .Observe_Copy: o.observed, o.binding = .Frozen_App_A, .Stapled_Image_A
	case .Checksum, .Manifest, .Cask, .Seal_Set, .Candidate_Reopen, .Copy_Reopen,
	     .Durable_Reopen, .Launcher_Reinspect: o.observed, o.binding = .Stapled_Image_A, .A
	case .Verify_Grant, .Candidate_Records, .Copy_Records, .Receipt: o.observed, o.binding = .A, .Stapled_Image_A
	case .Review_Approval, .Handoff_Grant: o.observed, o.binding = .A, .Destination_Binding
	case .Move: o.observed, o.binding = .Absent, .Destination_Binding
	}
	return o
}

@(private)
engine_commit :: proc(m: ^di.Machine, effect: di.Effect, outcome: di.Outcome) -> bool {
	request, ok := di.request(m^)
	return ok && request.effect == effect && di.complete(m, request, outcome) &&
		di.snapshot(m^).reply == .Accepted
}

@(private)
engine_prefix :: proc(last: di.Effect) -> (di.Machine, bool) {
	m := di.init()
	if !di.step(&m, .Begin, {request = {attempt = .A}}) do return m, false
	for n: u8 = 1; n <= u8(last); n += 1 {
		e := di.Effect(n)
		if !engine_commit(&m, e, engine_class(e)) do return m, false
	}
	return m, true
}

@(private)
engine_enter :: proc(r: ^Engine_Run, effect: di.Effect) -> bool {
	issued, ok := di.request(r.machine)
	r.boundary = {r.input.grant, issued.effect if ok else effect}
	return ok && issued.effect == effect
}

@(private)
engine_current :: proc(r: ^Engine_Run) -> Engine_Outcome {
	grant, now, o := r.fx.current(r.fx.data, r.boundary)
	if engine_bad(o) do return o
	if grant != r.boundary.grant || now == 0 || now < r.clock do return engine_refuse(.Authority)
	if now >= grant.deadline do return engine_refuse(.Timeout)
	r.clock = now
	return engine_ok()
}

@(private)
engine_stop :: proc(r: ^Engine_Run, outcome: Engine_Outcome, boundary_failure := false) -> Engine_Result {
	o := engine_normalize(outcome)
	e := r.boundary.step
	projected := di.Outcome{completion = .Failed}
	if o.status == .Unknown || o.cleanup != .None {
		projected.completion = .Unknown
		if e == .App_Accept && r.result.notary_ids[0] != {} do projected.observed = .A
		if e == .Dmg_Accept && r.result.notary_ids[1] != {} {
			projected.observed = .A if r.result.notary_ids[1] == r.result.notary_ids[0] else .B
		}
	} else if o.status == .Refused {
		projected = {completion = .Clean, observed = .Changed_Bytes if o.primary == .Stale else .Absent}
		if r.occupied do projected.observed = .Occupied
	}
	stop: di.Operation
	if boundary_failure && projected.completion != .Unknown {
		#partial switch o.primary {
		case .Cancelled: stop = .Cancel
		case .Timeout: stop = .Expired
		case .Authority: stop = .Custody_Lost
		}
	}
	// Compute the model's stop on a copy. Commit the terminal row only once
	// cleanup has reported whether custody can be relinquished.
	stopped := r.machine
	if stop != .Invalid {
		_ = di.step(&stopped, stop)
	} else {
		_ = engine_commit(&stopped, e, projected)
	}
	before := di.snapshot(stopped)
	if before.s.progress.consumed == 0 && o.status != .Unknown && o.cleanup == .None {
		r.machine = stopped
		r.result.row, r.result.outcome = before, o
		return r.result
	}
	cleanup := engine_normalize(r.fx.cleanup(r.fx.data, {
		boundary = r.boundary, set = r.set, attachment = r.attachment, attach_invocation = r.attach_invocation,
		attach_subject = r.attach_subject, mountpoint = r.input.paths.mountpoint, mountpoint_id = r.mountpoint_id,
		move_attempted = r.move_attempted, notary_ids = r.result.notary_ids,
		submissions = r.result.submissions, submission_dispatches = r.result.submission_dispatches,
	}))
	if engine_bad(cleanup) {
		if o.cleanup == .None do o.cleanup = cleanup.cleanup if cleanup.cleanup != .None else cleanup.primary
		o.status = .Unknown
		if before.s.phase != .Recovery {
			// Cleanup uncertainty fences the attempt without claiming the
			// outstanding effect itself (e.g. a submission) had an unknown result.
			stopped = r.machine
			_ = di.step(&stopped, .Lost_Acknowledgement)
		}
	} else if before.s.phase == .Recovery {
		_ = di.step(&stopped, .Contain, {outcome = {completion = .Clean}})
	}
	r.machine = stopped
	if before.s.phase == .Recovery do o.status = .Unknown
	r.result.row, r.result.outcome = di.snapshot(r.machine), o
	return r.result
}

@(private)
engine_complete :: proc(r: ^Engine_Run, outcome: Engine_Outcome) -> (bool, Engine_Result) {
	if engine_bad(outcome) do return false, engine_stop(r, outcome)
	if o := engine_current(r); engine_bad(o) {
		#partial switch r.boundary.step {
		case .Move, .App_Accept, .Dmg_Accept,
		     .Attach_Production, .Attach_Candidate, .Attach_Copy,
		     .Detach_Production, .Detach_Candidate, .Detach_Copy:
			return false, engine_stop(r, {.Unknown, o.primary, o.cleanup})
		}
		return false, engine_stop(r, o)
	}
	if !engine_commit(&r.machine, r.boundary.step, engine_class(r.boundary.step)) {
		return false, engine_stop(r, {.Unknown, .Invalid, .None})
	}
	return true, {}
}

@(private)
engine_effects_valid :: proc(f: ^Engine_Effects) -> bool {
	return f != nil && f.consume != nil && f.current != nil && f.preflight != nil &&
	       f.execute != nil && f.measure != nil && f.walk_app != nil && f.signature != nil &&
	       f.read_set != nil && f.cleanup != nil
}
