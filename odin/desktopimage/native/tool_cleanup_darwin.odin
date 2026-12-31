package imagenative

import di ".."
import dd "../../desktopdelivery"

// All records are immutable views from the existing owner and its independent
// observations. A comparison establishes consistency of those facts only.
// Returned plans borrow the owner's strings. They carry no handles or authority.
@(private)
Tool_Cleanup_Binding :: struct {
	request: Engine_Cleanup_Request, // independent projection of the engine request
	launch: dd.ID, // owner-issued operation child ID, never a PID
	parent_path: string,
	authority: Tool_Authority,
}

@(private)
Tool_Cleanup_Permission :: struct {
	boundary: Engine_Boundary,
	launch, call: dd.ID,
	now, deadline: u64, // local clock and separate finite containment deadline
	detach, scratch: bool, // independent post-stop permission, never the forward grant
}

@(private)
Tool_Cleanup_Move :: enum { Unknown, Unattempted, Unmoved, Moved }

@(private)
Tool_Cleanup_Mount :: struct {
	// True only for complete owner history, including failed launches.
	history_complete: bool,
	attach: Tool_Mount_Result,
	verified: Verified_Mount,
	// Retain the exact forward detach result even when no receipt was issued.
	forward_detach: Tool_Mount_Result,
	// Latest independently sampled association or absence. For a previously
	// detached image this must be newer than the detach's post sample.
	current: Tool_Mount_Frame,
	forward_before, forward_after: Tool_Mount_Frame,
	hdiutil, observed_tool: Named_Pin,
	readers_closed, offline: bool,
}

@(private)
Tool_Cleanup_Slot :: enum { Archive, Entitlements, Mount, Work }

@(private)
Tool_Cleanup_Target :: struct {
	slot: Tool_Cleanup_Slot,
	pin: Held_Metadata_Pin,
}

@(private)
Tool_Cleanup_Node :: struct {
	// An absent row is zero, with absence established by the exact listing.
	creation, named, held: Held_Metadata_Pin,
	private_name: bool, // exact name, mode, euid, no alias/ACL/special file
}

@(private)
Tool_Cleanup_Facts :: struct {
	launch: dd.ID,
	exclusive, child_final: bool, // exact reap/group/helper finality or proven no spawn
	preparation_close: Engine_Outcome, // includes closure of abandoned preparation
	move: Tool_Cleanup_Move,
	moved_root: dd.Root_ID, // exact set identity observed at the original destination
	move_destination: di.Manifest_Destination,
	mount: Tool_Cleanup_Mount,
	work_list_complete: bool, // held release parent and full work listing, with no unknown entries
	nodes: [Tool_Cleanup_Slot]Tool_Cleanup_Node,
}

@(private)
Tool_Cleanup_Detach :: struct {
	call: dd.ID,
	owned: Tool_Mount_Ownership,
	tool: Named_Pin,
	now, deadline: u64,
	before: Tool_Mount_Frame,
}

@(private)
Tool_Cleanup_Detach_Fact :: struct {
	execution: Tool_Execution,
	after: Tool_Mount_Frame,
	outcome: Engine_Outcome, // first primary/cleanup from the child custody path
}

@(private)
Tool_Cleanup_Scratch_Fact :: struct {
	launch, call: dd.ID,
	target: Tool_Cleanup_Target,
	before: Held_Metadata_Pin, // fresh named/held equality under continuing custody
	parent: dd.Root_ID,
	before_now: u64,
	// Direct observation in that same parent, after the exact leaf was
	// absent. No foreign name may have been changed.
	absent, synced, closed, private_before, empty_before: bool,
	outcome: Engine_Outcome,
}

@(private)
Tool_Cleanup_Plan :: struct {
	detach: Tool_Cleanup_Detach,
	scratch: [4]Tool_Cleanup_Target,
	count: int,
}

@(private)
Tool_Cleanup_Evaluation :: struct {
	plan: Tool_Cleanup_Plan,
	outcome: Engine_Outcome,
	detach_error: Tool_Error, // independently checked Tool_Error, never reverse mapped
	disappearance: Detach_Observation,
}

@(private)
tool_cleanup_fence :: proc(err := dd.Error.Recovery_Required) -> Engine_Outcome {
	return {.Unknown, err, .None}
}

@(private)
tool_cleanup_failed :: proc(o: Engine_Outcome) -> Engine_Outcome {
	normalized := engine_normalize(o)
	return {.Unknown, normalized.primary, normalized.cleanup}
}

@(private)
tool_cleanup_binding_valid :: proc(r: Engine_Cleanup_Request, b: Tool_Cleanup_Binding,
	f: ^Tool_Cleanup_Facts, work_name: string,
) -> bool {
	g, a := r.boundary.grant, b.authority
	scope: Tool_Scope
	switch g.operation {
	case .Invalid: return false
	case .Produce: scope = .Production
	case .Verify: scope = .Candidate
	case .Handoff: scope = .Copy
	}
	return r == b.request && b.launch != {} && f.launch == b.launch &&
		scope != .Invalid && a.scope == scope && a.attempt == g.attempt &&
		a.request_digest == g.request && a.policy_digest == g.policy && a.network == g.network &&
		a.deadline == g.deadline && g.deadline != 0 && g.run != {} && g.attempt != {} &&
		g.caller != {} && g.nonce != {} && g.request != {} && g.policy != {} &&
		root_pin_valid(g.parent) && tool_path_valid(b.parent_path) &&
		(r.set.parent == g.parent || r.set == {}) &&
		(g.namespace == .Release || g.namespace == .Fixture) &&
		(g.operation == .Handoff || g.destination == {}) &&
		tool_cleanup_mount_path(r.mountpoint, b.parent_path, work_name)
}

@(private)
tool_cleanup_move_known :: proc(r: Engine_Cleanup_Request, f: ^Tool_Cleanup_Facts) -> bool {
	if !r.move_attempted do return f.move == .Unattempted && f.moved_root == {} && f.move_destination == {}
	g := r.boundary.grant
	if g.operation != .Handoff || g.destination.parent != g.parent ||
	   f.move_destination != g.destination || !engine_leaf(g.destination.leaf) || r.set.parent != g.parent || !root_pin_valid(r.set.root) ||
	   r.set.root.device != g.parent.device || r.set.root == g.parent {
		return false
	}
	// These observations are independently retained from the original move.
	// A confirmed move still leaves the moved set outside the scratch plan.
	return f.move == .Unmoved && f.moved_root == {} ||
		f.move == .Moved && f.moved_root == r.set.root
}

@(private)
tool_cleanup_permission :: proc(r: Engine_Cleanup_Request, b: Tool_Cleanup_Binding,
	p: Tool_Cleanup_Permission,
) -> dd.Error {
	if p.boundary != r.boundary || p.launch != b.launch || p.call == {} ||
	   p.call == r.attach_invocation || p.call == r.submission_dispatches[0].invocation ||
	   p.call == r.submission_dispatches[1].invocation || p.now == 0 || p.deadline == 0 {
		return .Authority
	}
	return .Timeout if p.now >= p.deadline else .None
}

// An engine claim is optional after a started attach whose evidence could not
// be interpreted, or after a clean forward detach cleared the engine fields.
@(private)
tool_cleanup_attach_matches :: proc(r: Engine_Cleanup_Request, a: Attachment, detached: bool) -> bool {
	if detached && r.attachment == {} && r.attach_invocation == {} &&
	   r.attach_subject == {} && r.mountpoint_id == {} {
		return r.mountpoint == a.mountpoint
	}
	return (r.attachment == {} || r.attachment == a) && r.attach_invocation == a.invocation &&
		r.attach_subject == a.image && r.mountpoint == a.mountpoint && r.mountpoint_id == a.mountpoint_id
}

@(private)
tool_cleanup_mount_plan :: proc(r: Engine_Cleanup_Request, b: Tool_Cleanup_Binding,
	p: Tool_Cleanup_Permission, m: ^Tool_Cleanup_Mount, detach: ^Tool_Cleanup_Detach,
) -> Engine_Outcome {
	if !m.history_complete do return tool_cleanup_fence()
	no_attach := m.attach == {} ||
		(m.attach.call != {} && !m.attach.may_have_started && !m.attach.recovery_required &&
		 m.attach.execution_error == .Failed && m.attach.ownership == {} &&
		 m.attach.observed_attachment == {} && m.attach.disappearance == {} && m.attach.receipt == {})
	if no_attach && m.forward_detach == {} && m.verified == {} {
		if r.attachment == {} && r.attach_invocation == {} && r.attach_subject == {} && r.mountpoint_id == {} {
			return engine_ok()
		}
		return tool_cleanup_fence()
	}

	owned := m.attach.ownership
	a := owned.attachment
	if owned.authority != b.authority || !attachment_for(a, b.authority) ||
	   m.attach.call != a.invocation || m.attach.observed_attachment != a || !m.attach.may_have_started ||
	   owned.sample == 0 ||
	   !tool_cleanup_attach_matches(r, a, m.forward_detach != {}) {
		return tool_cleanup_fence(.Identity)
	}
	if m.forward_detach != {} {
		d := m.forward_detach
		disappeared, absent := tool_mount_disappearance(owned, d.call, m.forward_before, m.forward_after)
		if !absent || d.call == a.invocation || !d.may_have_started || d.recovery_required ||
		   d.execution_error != .None || d.evidence_error != .None || d.disappearance != disappeared ||
		   m.verified.attachment != a || m.verified.inventory == {} ||
		   d.receipt != (Tool_Receipt{
			attempt = a.attempt, invocation = d.call, request_digest = a.request_digest, scope = a.scope,
			intent = {.Detach, .DMG, false}, detached = a,
		   }) ||
		   m.current.sample <= m.forward_after.sample ||
		   !tool_mount_frame_matches(m.current, owned.authority, d.call, a.image, a.mountpoint,
			a.mountpoint_id, .Private_Empty_Visible) || !tool_mount_absent(m.current, a) {
			return tool_cleanup_fence()
		}
		return engine_ok()
	}

	// The reviewed containment obligation is for an owned residual before
	// verification. Any recorded forward detach also fences a second call.
	if m.verified != {} do return tool_cleanup_fence()
	if !p.detach || p.call == m.attach.call || !m.offline || !m.readers_closed {
		return tool_cleanup_fence(.Authority)
	}
	if err := tool_cleanup_permission(r, b, p); err != .None do return tool_cleanup_fence(err)
	if !named_pin_valid(m.hdiutil) || m.hdiutil.path != APPLE_PATH[.Hdiutil] || m.observed_tool != m.hdiutil {
		return tool_cleanup_fence(.Identity)
	}
	if _, current := tool_mount_owned_current(owned, a, m.current, p.call); !current {
		return tool_cleanup_fence(.Identity)
	}
	detach^ = {p.call, owned, m.hdiutil, p.now, p.deadline, m.current}
	return engine_ok()
}

@(private)
tool_cleanup_detach_outcome :: proc(d: Tool_Cleanup_Detach, f: ^Tool_Cleanup_Detach_Fact,
	e: ^Tool_Cleanup_Evaluation,
) -> Engine_Outcome {
	if f == nil do return tool_cleanup_fence()
	// This comparison uses the existing exit checker with the exact detach
	// role, original attachment, and independent containment clock and pin.
	a := d.owned.attachment
	inv := Tool_Invocation{
		id = d.call, authority = d.owned.authority, intent = {.Detach, .DMG, false}, tool = .Hdiutil,
		word_count = 3, words = {0 = APPLE_PATH[.Hdiutil], 1 = "detach", 2 = a.device},
		executable = d.tool, attachment = a, start_after = d.now, deadline = d.deadline,
	}
	err := check_tool_execution(&inv, f.execution)
	if err == .None && (f.execution.state < .Exited || f.execution.state >= .Unknown) {
		err = .Recovery_Required
	}
	e.detach_error = err
	disappeared, absent := tool_mount_disappearance(d.owned, d.call, d.before, f.after)
	e.disappearance = disappeared
	if engine_bad(f.outcome) do return tool_cleanup_failed(f.outcome)
	if err != .None {
		if err == .Recovery_Required do return {.Unknown, .Recovery_Required, .Recovery_Required}
		run: Engine_Run
		return tool_cleanup_failed(engine_tool_error(&run, err, true))
	}
	return engine_ok() if absent else tool_cleanup_fence()
}

@(private)
tool_cleanup_protected :: proc(r: Engine_Cleanup_Request, m: ^Tool_Cleanup_Mount, id: dd.Root_ID) -> bool {
	g, s, a := r.boundary.grant, r.set, m.attach.ownership.attachment
	return id == g.parent || id == g.workspace || id == g.metadata_owner || id == g.destination.parent ||
		id == s.root || id == s.casks_dir || id == s.image.id || id == s.checksum.id ||
		id == s.manifest.id || id == s.cask.id || id == a.image.id || id == a.mounted_root ||
		id == a.device_id || id == a.volume_device_id || id == m.hdiutil.id
}

@(private)
tool_cleanup_scratch_plan :: proc(r: Engine_Cleanup_Request, b: Tool_Cleanup_Binding, p: Tool_Cleanup_Permission,
	f: ^Tool_Cleanup_Facts, work_name: string, plan: ^Tool_Cleanup_Plan,
) -> Engine_Outcome {
	if !f.work_list_complete do return tool_cleanup_fence()
	g := r.boundary.grant
	work := f.nodes[.Work].creation.identity.id
	candidate: Tool_Cleanup_Plan
	for slot in Tool_Cleanup_Slot {
		n := f.nodes[slot]
		if n == {} do continue
		name := work_name
		kind := Held_Metadata_Kind.Directory
		root, parent := g.parent, g.parent
		switch slot {
		case .Work:
		case .Mount: name, root, parent = "mount", work, work
		case .Archive: name, kind, root, parent = "archive.zip", .File, work, work
		case .Entitlements: name, kind, root, parent = "empty.plist", .File, work, work
		}
		if (slot == .Archive || slot == .Entitlements) && g.operation != .Produce do return tool_cleanup_fence(.Identity)
		if slot == .Archive && r.submission_dispatches[0] != {} {
			dispatch, accepted := r.submission_dispatches[0], r.submissions[0]
			if dispatch.kind != .App_Zip || !app_submission_for(accepted, b.authority, {}) ||
			   accepted.invocation != dispatch.invocation || accepted.input_digest != dispatch.input.digest {
				return tool_cleanup_fence()
			}
		}
		pin := n.creation
		expected := Held_Metadata_Binding{run = g.run, attempt = g.attempt, request = g.request,
			root = root, parent = parent, kind = kind}
		copy(expected.slot[:], name)
		id := pin.identity.id
		a := f.mount.attach.ownership.attachment
		if !n.private_name || !root_pin_valid(parent) || !root_pin_valid(id) || id.device != g.parent.device ||
		   tool_cleanup_protected(r, &f.mount, id) ||
		   (a.mountpoint_id != {} && (id == a.mountpoint_id) != (slot == .Mount)) ||
		   pin != n.named || pin != n.held || pin.binding != expected || (pin.stamp != HELD_METADATA_ABSENT && (pin.stamp.tag != 2 || pin.stamp.digest == {})) {
			return tool_cleanup_fence(.Identity)
		}
		if slot == .Mount && a == {} {
			m := f.mount.current
			if m.authority != b.authority || m.call != p.call || m.sample == 0 ||
			   m.coverage != .Complete || !m.exclusive ||
			   m.directory != (Tool_Mount_Directory{r.mountpoint, id, .Private_Empty_Visible}) {
				return tool_cleanup_fence()
			}
			// No attach was recorded. Check for a foreign or overmounted
			// directory even on this path.
			for row in m.associations {
				if row.mountpoint == r.mountpoint || row.mountpoint_id == id || row.mounted_root == id {
					return tool_cleanup_fence()
				}
			}
		}
		for other in Tool_Cleanup_Slot {
			if slot != other && id == f.nodes[other].creation.identity.id do return tool_cleanup_fence(.Identity)
		}
		candidate.scratch[candidate.count] = {slot, pin}
		candidate.count += 1
	}
	if candidate.count > 0 {
		if !p.scratch || p.call == f.mount.attach.call || p.call == f.mount.forward_detach.call {
			return tool_cleanup_fence(.Authority)
		}
		if err := tool_cleanup_permission(r, b, p); err != .None do return tool_cleanup_fence(err)
	}
	plan.scratch, plan.count = candidate.scratch, candidate.count
	return engine_ok()
}

@(private)
tool_cleanup_mount_path :: proc(path, parent, work_name: string) -> bool {
	// Check each component independently, including the nonce-derived work
	// name, so a sibling prefix or a matching tail cannot select a target.
	if len(path) <= len("/mount") || !tool_path_valid(path) do return false
	work := path[:len(path)-len("/mount")]
	return tool_child(path, work, "mount") && tool_child(work, parent, work_name)
}

// Passive comparison of the supplied post-stop facts. Missing observations
// fence containment. The outer engine alone combines this outcome with its
// earlier outcome and recovery row.
@(private)
tool_cleanup_evaluate :: proc(r: Engine_Cleanup_Request, b: Tool_Cleanup_Binding, p: Tool_Cleanup_Permission,
	f: ^Tool_Cleanup_Facts, detach: ^Tool_Cleanup_Detach_Fact = nil, scratch: []Tool_Cleanup_Scratch_Fact = nil,
) -> (e: Tool_Cleanup_Evaluation) {
	e.outcome = tool_cleanup_fence(.Identity)
	if f == nil do return
	nonce: [32]u8
	leaf: [len("work-")+32]u8
	copy(leaf[:], "work-")
	copy(leaf[len("work-"):], tool_id_hex(r.boundary.grant.nonce, &nonce))
	work_name := string(leaf[:])
	if !tool_cleanup_binding_valid(r, b, f, work_name) do return
	if engine_bad(f.preparation_close) {
		e.outcome = tool_cleanup_failed(f.preparation_close)
		return
	}
	e.outcome = tool_cleanup_fence()
	if !f.exclusive || !f.child_final || !tool_cleanup_move_known(r, f) do return
	if r.boundary.grant.destination.leaf == work_name {
		e.outcome = tool_cleanup_fence(.Identity)
		return
	}

	e.outcome = tool_cleanup_mount_plan(r, b, p, &f.mount, &e.plan.detach)
	if engine_bad(e.outcome) do return
	if e.plan.detach.call != {} {
		e.outcome = tool_cleanup_detach_outcome(e.plan.detach, detach, &e)
		if engine_bad(e.outcome) do return
	} else if detach != nil {
		e.outcome = tool_cleanup_fence(.Identity)
		return
	}

	e.outcome = tool_cleanup_scratch_plan(r, b, p, f, work_name, &e.plan)
	if engine_bad(e.outcome) do return
	last := detach.execution.finished if detach != nil else p.now
	for obs, i in scratch {
		if i >= e.plan.count || obs.target != e.plan.scratch[i] || obs.before != obs.target.pin ||
		   obs.launch != b.launch || obs.call != p.call || obs.parent != obs.before.binding.parent ||
		   obs.before_now < last {
			e.outcome = tool_cleanup_fence(.Identity)
			return
		}
		if obs.before_now >= p.deadline {
			e.outcome = tool_cleanup_fence(.Timeout)
			return
		}
		last = obs.before_now
		if engine_bad(obs.outcome) {
			e.outcome = tool_cleanup_failed(obs.outcome)
			return
		}
		if !obs.private_before || !obs.absent || !obs.synced || !obs.closed ||
		   (obs.before.binding.kind == .Directory && !obs.empty_before) {
			e.outcome = tool_cleanup_fence()
			return
		}
	}
	if len(scratch) != e.plan.count do e.outcome = tool_cleanup_fence()
	return
}
