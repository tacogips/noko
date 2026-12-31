#+test

package imagenative

import "core:testing"
import dd "../../desktopdelivery"
import di ".."

CLEANUP_PARENT :: "/synthetic"
CLEANUP_WORK :: "work-02000000000000000000000000000000"
CLEANUP_MOUNT :: CLEANUP_PARENT + "/" + CLEANUP_WORK + "/mount"

@(private)
Tool_Cleanup_Test :: struct {
	request: Engine_Cleanup_Request,
	binding: Tool_Cleanup_Binding,
	permission: Tool_Cleanup_Permission,
	facts: Tool_Cleanup_Facts,
}

@(private)
tool_cleanup_test_scope :: proc(op: Engine_Operation, request: Engine_Cleanup_Request = {}) -> Tool_Cleanup_Test {
	r := request
	a := fixture().authority
	if r == {} {
		r = {
			boundary = {grant = {
				operation = op, namespace = .Fixture, attempt = a.attempt, request = a.request_digest,
				policy = a.policy_digest, network = a.network, deadline = a.deadline,
				run = {0 = 3}, caller = {0 = 4}, nonce = {0 = 2}, parent = {9, 1},
			}, step = .Sign_Outer},
			mountpoint = CLEANUP_MOUNT,
		}
	}
	g := r.boundary.grant
	a.attempt, a.request_digest, a.policy_digest, a.network, a.deadline = g.attempt, g.request, g.policy, g.network, g.deadline
	a.scope = .Production if op == .Produce else (.Candidate if op == .Verify else .Copy)
	return {
		request = r,
		binding = {r, {0 = 81}, CLEANUP_PARENT, a},
		permission = {r.boundary, {0 = 81}, {0 = 82}, 100, 130, true, true},
		facts = {
			launch = {0 = 81}, exclusive = true, child_final = true,
			preparation_close = {status = .Complete}, move = .Unattempted,
			mount = {history_complete = true}, work_list_complete = true,
		},
	}
}

@(private)
tool_cleanup_test_node :: proc(g: Engine_Grant, id, parent: dd.Root_ID, name: string,
	kind: Held_Metadata_Kind,
) -> Tool_Cleanup_Node {
	pin := Held_Metadata_Pin{
		binding = {run = g.run, attempt = g.attempt, request = g.request, root = parent, parent = parent, kind = kind},
		identity = {id = id, generation = 5},
		stamp = HELD_METADATA_ABSENT,
	}
	copy(pin.binding.slot[:], name)
	return {pin, pin, pin, true}
}

@(private)
tool_cleanup_test_scratch :: proc(x: ^Tool_Cleanup_Test) -> [4]Tool_Cleanup_Scratch_Fact {
	g := x.request.boundary.grant
	work := dd.Root_ID{9, 60}
	n := &x.facts.nodes
	n[.Work] = tool_cleanup_test_node(g, work, g.parent, CLEANUP_WORK, .Directory)
	n[.Mount] = tool_cleanup_test_node(g, {9, 20}, work, "mount", .Directory)
	n[.Archive] = tool_cleanup_test_node(g, {9, 61}, work, "archive.zip", .File)
	n[.Entitlements] = tool_cleanup_test_node(g, {9, 62}, work, "empty.plist", .File)
	x.facts.mount.current = {
		authority = x.binding.authority, call = x.permission.call, sample = 17, coverage = .Complete,
		exclusive = true, directory = {CLEANUP_MOUNT, {9, 20}, .Private_Empty_Visible},
	}
	rows: [4]Tool_Cleanup_Scratch_Fact
	for slot in Tool_Cleanup_Slot {
		pin := n[slot].creation
		rows[int(slot)] = {
			launch = x.binding.launch, call = x.permission.call,
			target = {slot, pin}, before = pin, parent = pin.binding.parent, before_now = 122+u64(slot),
			private_before = true, empty_before = true, absent = true, synced = true, closed = true,
			outcome = {status = .Complete},
		}
	}
	return rows
}

@(test)
native_cleanup_scratch_identity_and_order :: proc(t: ^testing.T) {
	x := tool_cleanup_test_scope(.Produce)
	rows := tool_cleanup_test_scratch(&x)
	r, b, p := x.request, x.binding, x.permission
	f := &x.facts
	good := tool_cleanup_evaluate(r, b, p, f, nil, rows[:])
	testing.expect_value(t, good.outcome, engine_ok())
	testing.expect_value(t, good.plan.count, 4)
	for row, i in rows do testing.expect_value(t, good.plan.scratch[i], row.target)

	Fault :: enum {
		Parent, Replacement, Birth, Role, Missing_Creation, Missing_Work, Same_Inode, Protected_Set,
		Foreign_Owner, Unlisted, Mounted, Foreign_Mount, Stale_Sample, Lost_Permission, Missing_Child,
		Wrong_Grant, Wrong_Launch, Wrong_Request_Submissions, Missing_Preparation_Close, Sibling_Prefix,
	}
	for fault in Fault {
		facts, permit, binding, request := f^, p, b, r
		nodes := &facts.nodes
		foreign_mount := [1]Mount_Observation{{mountpoint = "/foreign", mounted_root = {9, 20}}}
		switch fault {
		case .Parent: nodes[.Archive].held.binding.parent.inode += 1
		case .Replacement: nodes[.Archive].named.identity.id.inode += 1
		case .Birth: nodes[.Archive].held.identity.birth.tv_sec += 1
		case .Role: nodes[.Entitlements] = nodes[.Archive]
		case .Missing_Creation: nodes[.Archive].creation = {}
		case .Missing_Work: nodes[.Work] = {}
		case .Same_Inode:
			nodes[.Entitlements] = tool_cleanup_test_node(r.boundary.grant, {9, 61}, {9, 60}, "empty.plist", .File)
		case .Protected_Set:
			request.set = {parent = r.boundary.grant.parent, image = {id = {9, 61}}}
			binding.request = request
		case .Foreign_Owner: nodes[.Mount].private_name = false
		case .Unlisted: facts.work_list_complete = false
		case .Mounted: facts.mount.current.directory.state = .Private_Empty_Held
		case .Foreign_Mount: facts.mount.current.associations = foreign_mount[:]
		case .Stale_Sample: facts.mount.current.call[0] += 1
		case .Lost_Permission: permit.scratch = false
		case .Missing_Child: facts.child_final = false
		case .Wrong_Grant: permit.boundary.grant.nonce[0] += 1
		case .Wrong_Launch: facts.launch[0] += 1
		case .Wrong_Request_Submissions: request.notary_ids[1][0] += 1
		case .Missing_Preparation_Close: facts.preparation_close = {}
		case .Sibling_Prefix: request.mountpoint, binding.request.mountpoint = "/synthetic2/" + CLEANUP_WORK + "/mount", "/synthetic2/" + CLEANUP_WORK + "/mount"
		}
		got := tool_cleanup_evaluate(request, binding, permit, &facts, nil, rows[:])
		testing.expectf(t, got.outcome.status == .Unknown && got.plan.count == 0 && got.plan.detach.call == {}, "%v: %v", fault, got.outcome)
	}

	Observation :: enum { Reordered, Missing, Extra, Parent, Target, Before, Launch, Clock, Nonempty, Not_Absent, Unsynced, Unclosed, Error }
	for fault in Observation {
		bad := [5]Tool_Cleanup_Scratch_Fact{0 = rows[0], 1 = rows[1], 2 = rows[2], 3 = rows[3], 4 = rows[3]}
		count := 4
		expected := tool_cleanup_fence() if fault == .Missing || fault == .Nonempty ||
			fault == .Not_Absent || fault == .Unsynced || fault == .Unclosed else tool_cleanup_fence(.Identity)
		switch fault {
		case .Reordered: bad[3], bad[2] = bad[2], bad[3]
		case .Missing: count = 3
		case .Extra: count = 5
		case .Parent: bad[1].parent.inode += 1
		case .Target: bad[1].target.slot = .Work
		case .Before: bad[1].before.identity.generation += 1
		case .Launch: bad[1].launch[0] += 1
		case .Clock:
			bad[1].before_now = p.deadline
			expected = tool_cleanup_fence(.Timeout)
		case .Nonempty: bad[3].empty_before = false
		case .Not_Absent: bad[0].absent = false
		case .Unsynced: bad[2].synced = false
		case .Unclosed: bad[2].closed = false
		case .Error:
			bad[0].outcome = {.Failed, .Stale, .Busy}
			bad[1].outcome = {.Unknown, .Cancelled, .Recovery_Required}
			expected = {.Unknown, .Stale, .Busy}
		}
		got := tool_cleanup_evaluate(r, b, p, f, nil, bad[:count])
		testing.expectf(t, got.outcome == expected, "%v: got %v want %v", fault, got.outcome, expected)
	}
}

@(test)
native_cleanup_move_and_submission_retention :: proc(t: ^testing.T) {
	x := tool_cleanup_test_scope(.Produce)
	rows := tool_cleanup_test_scratch(&x)
	r, b, p := x.request, x.binding, x.permission
	r.submission_dispatches[0] = {{0 = 23}, .App_Zip, {1024, {0 = 42}}}
	r.notary_ids[0] = {0 = 5}
	b.request = r
	e := tool_cleanup_evaluate(r, b, p, &x.facts, nil, rows[:])
	testing.expect_value(t, e.outcome, tool_cleanup_fence())
	testing.expect_value(t, e.plan.count, 0)
	r.submissions[0] = {r.boundary.grant.attempt, {0 = 23}, r.boundary.grant.request, .App_Zip, {0 = 42}, {{0 = 5}, .Accepted}}
	b.request = r
	e = tool_cleanup_evaluate(r, b, p, &x.facts, nil, rows[:])
	testing.expect_value(t, e.outcome, engine_ok())

	x = tool_cleanup_test_scope(.Handoff)
	r, b, p = x.request, x.binding, x.permission
	r.move_attempted = true
	r.set = {parent = {9, 1}, root = {9, 40}}
	r.boundary.grant.destination = {r.set.parent, "handoff"}
	b.request, p.boundary = r, r.boundary
	x.facts.move_destination = r.boundary.grant.destination
	for move in Tool_Cleanup_Move {
		x.facts.move = move
		x.facts.moved_root = r.set.root if move == .Moved else {}
		e = tool_cleanup_evaluate(r, b, p, &x.facts)
		expected := engine_ok() if move == .Unmoved || move == .Moved else tool_cleanup_fence()
		testing.expectf(t, e.outcome == expected && e.plan.count == 0 && e.plan.detach.call == {}, "%v: %v", move, e.outcome)
	}
	x.facts.moved_root = {9, 41}
	testing.expect_value(t, tool_cleanup_evaluate(r, b, p, &x.facts).outcome, tool_cleanup_fence())
	x.facts.moved_root = r.set.root
	x.facts.move_destination.leaf = "other"
	testing.expect_value(t, tool_cleanup_evaluate(r, b, p, &x.facts).outcome, tool_cleanup_fence())
}

@(test)
native_cleanup_owned_detach_and_verified_residual :: proc(t: ^testing.T) {
	m: Tool_Mount_Test
	if !tool_mount_test_init(t, &m) do return
	m.f.paths.mountpoint, m.f.mount.mountpoint = CLEANUP_MOUNT, CLEANUP_MOUNT
	m.associations[0] = m.f.mount
	m.before.directory.path, m.after.directory.path = CLEANUP_MOUNT, CLEANUP_MOUNT
	attach_pre := fixture_preflight(&m.f, .Hdiutil, 1, m.f.dmg)
	inv_attach, build_error := build_tool(&m.f.policy, m.f.authority, m.f.paths, {.Attach, .DMG, false}, attach_pre)
	if !testing.expect_value(t, build_error, Tool_Error.None) do return
	m.inv = inv_attach
	// A failed attach can nonetheless leave an independently proven device.
	attach := tool_mount_after_attach(&m.inv, fixture_exec(&m.f, &m.inv, "not an attach plist"), m.before, m.after)
	a := attach.ownership.attachment
	if !testing.expect(t, a != {} && attach.recovery_required && attach.receipt == {}) do return
	x := tool_cleanup_test_scope(.Produce)
	rows := tool_cleanup_test_scratch(&x)
	x.request.attach_invocation, x.request.attach_subject, x.request.mountpoint_id = a.invocation, a.image, a.mountpoint_id
	x.binding.request = x.request
	x.facts.mount.attach = attach
	x.facts.mount.current = m.after
	x.facts.mount.current.call, x.facts.mount.current.sample = x.permission.call, 20
	x.facts.mount.hdiutil, x.facts.mount.observed_tool = m.inv.executable, m.inv.executable
	x.facts.mount.offline, x.facts.mount.readers_closed = true, true
	r, b, p := x.request, x.binding, x.permission
	f := &x.facts
	after := m.before
	after.call, after.sample = p.call, 21
	execution := fixture_exec(&m.f, &m.inv)
	execution.invocation, execution.intent = p.call, {.Detach, .DMG, false}
	d := Tool_Cleanup_Detach_Fact{execution, after, engine_ok()}
	e := tool_cleanup_evaluate(r, b, p, f, &d, rows[:])
	testing.expect_value(t, e.outcome, engine_ok())
	testing.expect_value(t, e.plan.detach.owned, attach.ownership)
	testing.expect(t, e.disappearance.unmounted && e.disappearance.device_detached)
	testing.expect_value(t, e.detach_error, Tool_Error.None)

	Fault :: enum {
		No_Owner, Wrong_Claim, Stale, Detached_Already, Ambiguous, Foreign_Node, Offline, Reader, Tool, Expired,
		Verified, Forward_Attempt, Wrong_Call, Nonzero, Unreaped, Lingering, Partial, Teardown,
	}
	for fault in Fault {
		facts, request, binding, permit, done := f^, r, b, p, d
		related := m.devices
		observations := m.associations
		switch fault {
		case .No_Owner: facts.mount.attach.ownership = {}
		case .Wrong_Claim:
			request.attachment = a
			request.attachment.volume_device = "/dev/disk77s3"
			binding.request = request
		case .Stale: facts.mount.current.sample = attach.ownership.sample
		case .Detached_Already: facts.mount.current = d.after
		case .Ambiguous:
			observations[1] = observations[0]
			facts.mount.current.associations = observations[:]
		case .Foreign_Node:
			related[3].id = related[0].id
			facts.mount.current.devices = related[:]
		case .Offline: facts.mount.offline = false
		case .Reader: facts.mount.readers_closed = false
		case .Tool: facts.mount.observed_tool.digest[0] += 1
		case .Expired: permit.now = permit.deadline
		case .Verified: facts.mount.verified = {a, {0 = 9}}
		case .Forward_Attempt: facts.mount.forward_detach = {call = {0 = 53}, may_have_started = true, recovery_required = true}
		case .Wrong_Call: done.execution.invocation[0] += 1
		case .Nonzero: done.execution.exit_code = 7
		case .Unreaped: done.execution.reaped = false
		case .Lingering: done.after.devices = related[1:]
		case .Partial: done.after.coverage = .Partial
		case .Teardown: done.outcome = {.Unknown, .Bounds, .Busy}
		}
		got := tool_cleanup_evaluate(request, binding, permit, &facts, &done, rows[:])
		testing.expectf(t, got.outcome.status == .Unknown && got.plan.count == 0, "%v: %v", fault, got.outcome)
		testing.expectf(t, (got.plan.detach.call == {}) == (fault < .Wrong_Call), "%v", fault)
		if fault == .Nonzero {
			testing.expect_value(t, got.outcome, tool_cleanup_fence(.IO))
			testing.expect_value(t, got.detach_error, Tool_Error.Failed)
			testing.expect_value(t, got.disappearance, e.disappearance)
		}
		if fault == .Expired do testing.expect_value(t, got.outcome, tool_cleanup_fence(.Timeout))
		if fault == .Unreaped do testing.expect_value(t, got.outcome, Engine_Outcome{.Unknown, .Recovery_Required, .Recovery_Required})
		if fault == .Teardown do testing.expect_value(t, got.outcome, done.outcome)
	}

	// The forward path uses the public tool builder and the existing actual
	// detach interpreter. Cleanup never produces a receipt for containment.
	verified := Verified_Mount{a, {0 = 9}}
	pre := fixture_preflight(&m.f, .Hdiutil, 3)
	pre.verified_mount, pre.current_mount = verified, m.f.mount
	inv, err := build_tool(&m.f.policy, m.f.authority, m.f.paths, {.Detach, .DMG, false}, pre)
	if !testing.expect_value(t, err, Tool_Error.None) do return
	before := f.mount.current
	before.call, after.call = inv.id, inv.id
	clean := tool_mount_after_detach(&inv, attach.ownership, verified, verified, fixture_exec(&m.f, &inv), before, after, true)
	if !testing.expect(t, clean.receipt.detached == a) do return
	f.mount.verified, f.mount.forward_detach = verified, clean
	f.mount.forward_before, f.mount.forward_after = before, after
	f.mount.current = after
	f.mount.current.sample += 1
	r.attachment, r.attach_invocation, r.attach_subject, r.mountpoint_id = {}, {}, {}, {}
	b.request = r
	observed := tool_cleanup_evaluate(r, b, p, f, nil, rows[:])
	testing.expect_value(t, observed.outcome, engine_ok())
	testing.expect_value(t, observed.plan.detach.call, dd.ID{})
	f.mount.current.sample = after.sample
	testing.expect_value(t, tool_cleanup_evaluate(r, b, p, f, nil, rows[:]).outcome, tool_cleanup_fence())
}

@(test)
native_cleanup_public_engine_precedence :: proc(t: ^testing.T) {
	for earlier in ([2]dd.Error{.None, .Busy}) {
		for later in ([3]Engine_Outcome{engine_ok(), {.Failed, .Timeout, .Stale}, {.Unknown, .None, .IO}}) {
			f: Engine_Test
			engine_test_init(&f, context.allocator)
			f.input.paths.mountpoint = CLEANUP_PARENT + "/work-01000000000000000000000000000000/mount"
			f.outer_sign_failure = {.Unknown, .Bounds, earlier}
			f.cleanup_failure = later
			fx := engine_test_effects(&f)
			fx.cleanup = proc(data: rawptr, r: Engine_Cleanup_Request) -> Engine_Outcome {
				owner := cast(^Engine_Test)data
				owner.cleanups += 1
				x := tool_cleanup_test_scope(.Produce, r)
				x.facts.preparation_close = owner.cleanup_failure
				return tool_cleanup_evaluate(r, x.binding, x.permission, &x.facts).outcome
			}
			result := engine_produce(&f.input, &fx)
			expected := earlier if earlier != .None else later.cleanup
			testing.expect_value(t, result.outcome, Engine_Outcome{.Unknown, .Bounds, expected})
			testing.expect_value(t, result.row.s.phase, di.Phase.Recovery)
			testing.expect_value(t, result.row.s.cleanup, di.Cleanup.Contained if later == engine_ok() else .Pending)
			testing.expect_value(t, result.tool, Tool_Error.Invalid)
			testing.expect_value(t, f.cleanups, 1)
			testing.expect_value(t, result.produced, Engine_Produced{})
		}
	}
}
