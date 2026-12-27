#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"
import "core:mem"

@(private="file")
PARENT_JSON :: `{"format":"noko-local-v1","id":"parent","entryStepId":"a","nodes":[{"id":"lit","kind":"literal","text":"seed"},{"id":"p","kind":"pass"}],"steps":[{"id":"a","nodeId":"lit"},{"id":"b","nodeId":"p"},{"id":"c","nodeId":"p"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}},{"fromStepId":"b","target":{"kind":"local","toStepId":"c"}}]}`
@(private="file")
CHILD_SINK :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"lit","kind":"literal","text":"child-sink"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"lit"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
CHILD_FAIL :: `{"format":"noko-local-v1","id":"child","entryStepId":"a","nodes":[{"id":"p","kind":"pass"},{"id":"f","kind":"fail"}],"steps":[{"id":"a","nodeId":"p"},{"id":"b","nodeId":"f"}],"transitions":[{"fromStepId":"a","target":{"kind":"local","toStepId":"b"}}]}`
@(private="file")
SINGLE_JSON :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private="file")
Fam_Fixture :: struct {
	test: ^testing.T,
	path: [18]u8,
	a: mem.Allocator,
	directory, root_held: bool,
	root: posix.FD,
	meta: Metadata,
	owner: Owner,
	token: u64,
	plans: Family_Plans,
	wrong_child: ^fc.Plan,
	header: Family_Image_Header,
	head, scratch: ^rs.Family_Workspace,
	stamp: Stamp,
}

@(private="file")
fam_ref :: proc(text: string) -> rs.Ref {
	return {size = u32(len(text)), hash = hash_bytes(transmute([]u8)text)}
}

// Heap allocated because the owner points at itself and workspaces are large.
@(private="file")
fam_open :: proc(t: ^testing.T, child_json: string, limit: u32) -> ^Fam_Fixture {
	fx := fam_build(t, child_json, limit, context.allocator)
	testing.expect(t, fx != nil, "family fixture setup")
	return fx
}

@(private = "file")
fam_build :: proc(t: ^testing.T, child_json: string, limit: u32, a: mem.Allocator, audit: ^Fixture_Root_Audit = nil) -> ^Fam_Fixture {
	fx, err := new(Fam_Fixture, a)
	if err != nil || fx == nil {return nil}
	fx.test, fx.a = t, a
	published := false
	defer if !published {fam_cleanup(fx, audit)}
	fx.path = [18]u8{'.','r','a','v','e','n','/','f','a','m','-','X','X','X','X','X','X',0}
	if !fixture_stage(audit, .Directory) {return nil}
	if posix.mkdtemp(&fx.path[0]) == nil {return nil}
	fx.directory = true
	if audit != nil {audit.path = fx.path}
	if !fixture_stage(audit, .Open) {return nil}
	fx.root = posix.open(cstring(&fx.path[0]), {.DIRECTORY})
	if fx.root < 0 {return nil}
	fx.root_held = true
	if audit != nil {audit.fd, audit.path = fx.root, fx.path}
	if !fixture_stage(audit, .Metadata) {return nil}
	meta, ok := fd_metadata(i32(fx.root))
	if !ok {return nil}
	fx.meta = meta
	code: fc.Code
	fx.plans.parent, code = fc.plan_compile(transmute([]u8)string(PARENT_JSON), a)
	if code != .None || fx.plans.parent == nil {return nil}
	fx.plans.child, code = fc.plan_compile_seeded(transmute([]u8)child_json, a)
	if code != .None || fx.plans.child == nil {return nil}
	fx.wrong_child, code = fc.plan_compile_seeded(transmute([]u8)string(CHILD_FAIL), a)
	if code != .None || fx.wrong_child == nil {return nil}
	if !fixture_stage(audit, .Shape) {return nil}
	call, shaped := rs.family_shape(fx.plans.parent, fx.plans.child)
	if !shaped {return nil}
	fx.header.family = {
		root = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = limit, deadline_ms = 1000},
		child_definition = {0 = 3}, child_policy = {0 = 4},
		input = fam_ref("seed"), call_step = call,
	}
	fx.header.pins = {device = meta.device, inode = meta.inode, boot = 9, policy_version = FAMILY_POLICY_VERSION, parent_length = 120, child_length = 140}
	family_bind_policy(&fx.header.family, fx.header.pins)
	if !fixture_stage(audit, .Header) {return nil}
	if !family_image_header_valid(fx.header) {return nil}
	work, ready := fixture_workspaces(rs.Family_Workspace, 2, a)
	if !ready {return nil}
	fx.head, fx.scratch = work[0], work[1]
	// A mismatched inode makes the real acquire reject after its duplicate open.
	inode := meta.inode
	if !fixture_stage(audit, .Acquire) {inode ~= 1}
	token, status := acquire(&fx.owner, i32(fx.root), meta.device, inode)
	fx.token = token
	if token == 0 || status.reason != .None {return nil}
	if audit != nil {
		audit.owner_fds = {posix.FD(fx.owner.root_fd), posix.FD(fx.owner.lock_fd)}
		audit.owner_held = true
	}
	published = true
	return fx
}

@(private="file")
fam_cleanup :: proc(fx: ^Fam_Fixture, audit: ^Fixture_Root_Audit = nil) {
	if fx.owner.live {
		status := close(&fx.owner, fx.token)
		testing.expect_value(fx.test, status.reason, Reason.None)
		if audit != nil {audit.owner_closed = status.reason == .None && !fx.owner.live}
	}
	if fx.root_held {
		for name in ([?]cstring{"0000000000000007/journal", "0000000000000007/pending", "0000000000000008/journal", "0000000000000008/pending"}) {
			fixture_unlink(fx.test, fx.root, name, {})
		}
		fixture_unlink(fx.test, fx.root, "0000000000000007", {.REMOVEDIR})
		fixture_unlink(fx.test, fx.root, "0000000000000008", {.REMOVEDIR})
		fixture_unlink(fx.test, fx.root, "owner.lock", {})
		closed := posix.close(fx.root)
		testing.expect_value(fx.test, closed, posix.result.OK)
		if audit != nil {
			audit.closes += 1
			audit.closed = closed == .OK
		}
	}
	if fx.directory {
		removed := posix.rmdir(cstring(&fx.path[0]))
		testing.expect_value(fx.test, removed, posix.result.OK)
		if audit != nil {audit.removed = removed == .OK}
	}
	work := [2]^rs.Family_Workspace{fx.head, fx.scratch}
	fixture_free_workspaces(work[:], fx.a)
	fc.plan_release(&fx.wrong_child)
	fc.plan_release(&fx.plans.child)
	fc.plan_release(&fx.plans.parent)
	free(fx, fx.a)
}

@(private="file")
fam_create :: proc(t: ^testing.T, fx: ^Fam_Fixture) -> bool {
	res, stamp := create_family(&fx.owner, fx.token, fx.header, fx.plans, fx.head)
	fx.stamp = stamp
	return testing.expect(t, res.status.reason == .None && res.revision == 1 && stamp.revision == 1)
}

// Prepare the production decision, then publish it. A store refusal keeps the
// cursor and reports the reason. A kernel refusal reports its own status.
@(private="file")
fam_step :: proc(fx: ^Fam_Fixture, now: u64, command: rs.Family_Command) -> (Reason, rs.Status) {
	identity := fx.header.family.root.identity
	d := rs.family_prepare(fx.head, fx.plans.parent, fx.plans.child, identity, fx.head.revision, {now_ms = now}, command, fx.scratch)
	if d.status != .Prepared {return .None, d.status}
	res, next := append_family(&fx.owner, fx.token, fx.stamp, fx.head, fx.plans, {now_ms = now}, command, d.record, fx.scratch)
	if res.status.reason != .None {return res.status.reason, d.status}
	fx.stamp = next
	fx.head, fx.scratch = fx.scratch, fx.head
	return .None, d.status
}

@(private="file")
fam_member :: proc(t: ^testing.T, fx: ^Fam_Fixture, op: rs.Family_Op, now: u64) -> bool {
	reason, status := fam_step(fx, now, {op = op, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return false}
	key := fx.head.parent.active[0].key
	if op == .Child {key = fx.head.child.active[0].key}
	reason, status = fam_step(fx, now+1, {op = op, event = {op = .Dispatch, key = key}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return false}
	reason, status = fam_step(fx, now+2, {op = op, event = {op = .Complete, key = key, outcome = .Success}})
	return testing.expect(t, reason == .None && status == .Prepared)
}

@(private="file")
fam_reacquire :: proc(fx: ^Fam_Fixture) -> Status {
	if fx.token != 0 {close(&fx.owner, fx.token)}
	fx.owner = {}
	fx.token = 0
	token, status := acquire(&fx.owner, i32(fx.root), fx.meta.device, fx.meta.inode)
	if status.reason == .None {fx.token = token}
	return status
}

// A rebuild reuses the live pair as its two unpublished workspaces.
@(private="file")
fam_rebuild :: proc(fx: ^Fam_Fixture) -> Status {
	first, second := fx.head, fx.scratch
	head, stamp, status := rebuild_family(&fx.owner, fx.token, fx.header, fx.plans, first, second)
	if status.reason != .None {return status}
	fx.head, fx.stamp = head, stamp
	fx.scratch = second
	if head == second {fx.scratch = first}
	return status
}

// A new owner stands in for a new process after the old one is gone.
@(private="file")
fam_reopen :: proc(t: ^testing.T, fx: ^Fam_Fixture) -> bool {
	if status := fam_reacquire(fx); !testing.expect(t, status.reason == .None) {return false}
	status := fam_rebuild(fx)
	return testing.expect(t, status.reason == .None)
}

@(private="file")
fam_select_fail :: proc "contextless" (dir, pinned: i32) -> Reason {return .IO}

// The rename and both barriers happened but the acknowledgement was lost.
@(private="file")
fam_select_after :: proc "contextless" (dir, pinned: i32) -> Reason {
	native_select(dir, pinned)
	return .IO
}

@(private="file")
Fam_Count :: struct {frames, links: int}

@(private="file")
fam_observe :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Family_Record) {
	count := cast(^Fam_Count)ctx
	count.frames += 1
	if record != nil && record.op == .Publish_Call {count.links += 1}
}

@(private = "file")
Fam_Release_Witness :: struct {
	wanted, returned: u8,
	calls: int,
	valid: [2]bool,
	directory: [2]bool,
	closed: [2]bool,
}

@(private = "file")
fam_witness_release :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {
	w := (^Fam_Release_Witness)(ctx)
	index := w.calls
	w.calls += 1
	meta: posix.stat_t
	valid := posix.fstat(posix.FD(fd), &meta) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if index >= len(w.valid) {return false}
	w.valid[index] = valid
	w.directory[index] = valid && posix.S_ISDIR(meta.st_mode)
	w.closed[index] = closed
	bit := u8(1) << u8(index)
	if !closed || w.wanted & bit != 0 {
		w.returned |= bit
		return false
	}
	return true
}

@(private = "file")
fam_checked_snapshot :: proc(t: ^testing.T, root: posix.FD, id: u64, durable: bool,
	want: Reason, header: Family_Image_Header = {}) {
	for mask in u8(0) ..= 3 {
		w := Fam_Release_Witness{wanted = mask}
		got_header, head, status := family_committed_releasing(i32(root), id, nil, nil, nil, nil,
			durable, fam_witness_release, &w)
		reason := Reason.IO if want == .None && mask != 0 else want
		testing.expectf(t, w.calls == 2 && w.valid == [2]bool{true, true} &&
			w.directory == [2]bool{false, true} && w.closed == [2]bool{true, true} &&
			w.returned == mask, "release mask %d: %v", mask, w)
		testing.expect_value(t, status.reason, reason)
		if reason == .None {
			testing.expect(t, status.revision == 1 && got_header == header && head.summary.revision == 1)
		} else {
			testing.expect(t, status.revision == 0 && got_header == (Family_Image_Header{}) && head == (Family_Head{}))
		}
		_, usable := fd_metadata(i32(root))
		testing.expect(t, usable, "borrowed root remains open")
	}
	_, _, reread := family_committed(i32(root), id)
	testing.expect_value(t, reread.reason, want)
}

@(test)
family_create_selects_reads_and_splits_versions :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	header, head, status := family_committed(i32(fx.root), 7)
	testing.expect(t, status.reason == .None && status.revision == 1 && header == fx.header)
	testing.expect(t, head.summary.revision == 1 && head.link.phase == .None && head.charged == 0 && head.summary.terminal == (rs.Terminal{}))
	// Version one cannot read a family and the family reader cannot read version one.
	_, _, single := committed(i32(fx.root), 7)
	testing.expect(t, single.reason == .Corrupt)
	// A reopened owner rebuilds the same head.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.revision == 1 && fx.stamp.digest == head.summary.digest && !fx.owner.recovery_required)

	json := SINGLE_JSON
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 8, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
	binding := Binding{plan = plan, identity = h.identity}
	work, made, ready := fixture_create(1, &fx.owner, fx.token, h, binding)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	defer if fx.owner.live {testing.expect_value(t, close(&fx.owner, fx.token).reason, Reason.None)}
	if !testing.expect(t, made.status.reason == .None) {return}
	_, _, unsupported := family_committed(i32(fx.root), 8)
	testing.expect(t, unsupported.reason == .Unsupported)
	fam_checked_snapshot(t, fx.root, 8, false, .Unsupported)
	other := fx.header
	other.family.root.identity.run_id = 8
	family_bind_policy(&other.family, other.pins)
	saved := fx.header
	fx.header = other
	rebuilt := fam_rebuild(fx)
	fx.header = saved
	testing.expect(t, rebuilt.reason == .Unsupported)
	// A second create of the same ID is stale and never replaces the family.
	again, _ := create_family(&fx.owner, fx.token, fx.header, fx.plans, fx.scratch)
	testing.expect(t, again.status.reason == .Stale)
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.revision == 1)
}

@(test)
family_reopen_cuts_reach_the_committed_sink :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	if !fam_member(t, fx, .Parent, 1) {return}
	reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	// Cut before the reservation. The parked entry was never launched.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.link.phase == .None && !family_needs_recovery(fx.head))
	key := fx.head.parent.active[0].key
	// No child exists or may start before the durable reservation.
	_, status = fam_step(fx, 5, {op = .Start_Child, key = key})
	testing.expect(t, status == .Stale)
	early := rs.Family_Record{identity = fx.header.family.root.identity, expected = fx.head.revision, revision = fx.head.revision+1, now_ms = 5, op = .Start_Child}
	refused, _ := append_family(&fx.owner, fx.token, fx.stamp, fx.head, fx.plans, {now_ms = 5}, {op = .Start_Child, key = key}, early, fx.scratch)
	testing.expect(t, refused.status.reason == .Invalid)
	_, head, read := family_committed(i32(fx.root), 7)
	testing.expect(t, read.reason == .None && head.summary.revision == fx.head.revision)
	reason, status = fam_step(fx, 5, {op = .Reserve_Call, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	// Cut after the reservation and before the child exists.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.link.phase == .Reserved && fx.head.child.revision == 0 && !family_needs_recovery(fx.head) && !fx.owner.recovery_required)
	_, status = fam_step(fx, 6, {op = .Reserve_Call, key = key})
	testing.expect(t, status == .Stale)
	reason, status = fam_step(fx, 6, {op = .Start_Child, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	// Cut after the child create. A second start is a stale claimant.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.link.phase == .Started && fx.head.child.revision == 1 && fx.head.charged == 3)
	_, status = fam_step(fx, 7, {op = .Start_Child, key = key})
	testing.expect(t, status == .Stale)
	if !fam_member(t, fx, .Child, 7) {return}
	if !fam_reopen(t, fx) {return}
	if !fam_member(t, fx, .Child, 10) {return}
	// Cut after the join and before publication.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.link.phase == .Settled && fx.head.link.sink == fam_ref("child-sink"))
	reason, status = fam_step(fx, 13, {op = .Publish_Call, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	_, status = fam_step(fx, 14, {op = .Publish_Call, key = key})
	testing.expect(t, status == .Stale)
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.link.phase == .Consumed)
	_, status = fam_step(fx, 14, {op = .Publish_Call, key = key})
	testing.expect(t, status == .Stale)
	if !fam_member(t, fx, .Parent, 14) {return}

	count: Fam_Count
	header, final, read_status := family_committed(i32(fx.root), 7, nil, nil, fam_observe, &count)
	testing.expect(t, read_status.reason == .None && header == fx.header)
	testing.expect(t, final.link.phase == .Consumed && final.charged == 6 && final.summary.terminal.cause == .Succeeded)
	testing.expect(t, final.summary.terminal.sink == fam_ref("child-sink") && final.summary.revision == fx.head.revision)
	testing.expect(t, u64(count.frames) == final.summary.revision && count.links == 1)
	// A finished family stays closed after another reopen and never launches.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.head.parent.terminal.cause == .Succeeded && !fx.owner.recovery_required)
	_, status = fam_step(fx, 20, {op = .Parent, event = {op = .Reserve}})
	testing.expect(t, status == .Frozen)
}

@(test)
family_orphaned_dispatch_freezes_without_redispatch :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 8)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	if !fam_member(t, fx, .Parent, 1) {return}
	reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	key := fx.head.parent.active[0].key
	reason, status = fam_step(fx, 5, {op = .Reserve_Call, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	reason, status = fam_step(fx, 6, {op = .Start_Child, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	reason, status = fam_step(fx, 7, {op = .Child, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	// A reserved and never dispatched job may continue after takeover.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, !family_needs_recovery(fx.head) && !fx.owner.recovery_required)
	child_key := fx.head.child.active[0].key
	reason, status = fam_step(fx, 8, {op = .Child, event = {op = .Dispatch, key = child_key}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	// The dispatched job has no confirmed settlement after takeover.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, family_needs_recovery(fx.head) && fx.owner.recovery_required)
	before := fx.head.revision
	reason, status = fam_step(fx, 9, {op = .Child, event = {op = .Complete, key = child_key, outcome = .Success}})
	testing.expect(t, status == .Prepared && reason == .Invalid)
	_, _, read := family_committed(i32(fx.root), 7)
	testing.expect(t, read.reason == .None && read.revision == before)
	reason, status = fam_step(fx, 9, {op = .Stop, event = {op = .Stop, reason = .Cancel}})
	testing.expect(t, reason == .None && status == .Prepared)
	_, final, read_after := family_committed(i32(fx.root), 7)
	testing.expect(t, read_after.reason == .None && final.summary.terminal.cause == .Cancelled && final.link.phase == .Started)
	if !fam_reopen(t, fx) {return}
	_, status = fam_step(fx, 10, {op = .Child, event = {op = .Complete, key = child_key, outcome = .Success}})
	testing.expect(t, status == .Frozen)
}

@(test)
family_rejects_wrong_binding_stale_cursor_and_wrong_plans :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	if !fam_member(t, fx, .Parent, 1) {return}
	old := fx.stamp
	old_head := fx.head
	if !fam_reopen(t, fx) {return}
	// The earlier cursor and head are revoked by the takeover.
	record := rs.Family_Record{identity = fx.header.family.root.identity, expected = fx.head.revision, revision = fx.head.revision+1, now_ms = 5, op = .Parent}
	stale, _ := append_family(&fx.owner, fx.token, old, old_head, fx.plans, {now_ms = 5}, {op = .Parent, event = {op = .Reserve}}, record, fx.scratch)
	testing.expect(t, stale.status.reason == .Stale)

	saved := fx.header
	// Every changed pin changes the policy digests and the binding.
	changed := saved
	changed.pins.boot += 1
	family_bind_policy(&changed.family, changed.pins)
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Identity_Mismatch)
	changed = saved
	changed.pins.parent_length += 1
	family_bind_policy(&changed.family, changed.pins)
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Identity_Mismatch)
	changed = saved
	changed.family.input = fam_ref("other")
	family_bind_policy(&changed.family, changed.pins)
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Identity_Mismatch)
	// A pin that no longer matches the store directory and an unbound policy.
	changed = saved
	changed.pins.inode += 1
	family_bind_policy(&changed.family, changed.pins)
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Invalid)
	changed = saved
	changed.pins.boot += 1
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Invalid)
	changed = saved
	changed.family.root.identity.run_id = 9
	family_bind_policy(&changed.family, changed.pins)
	fx.header = changed
	testing.expect(t, fam_rebuild(fx).reason == .Missing)
	fx.header = saved
	testing.expect(t, fam_rebuild(fx).reason == .None)

	// Finish the call so the child records exist, then replay with another child.
	reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	key := fx.head.parent.active[0].key
	reason, status = fam_step(fx, 5, {op = .Reserve_Call, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	reason, status = fam_step(fx, 6, {op = .Start_Child, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	if !fam_member(t, fx, .Child, 7) {return}
	if !fam_member(t, fx, .Child, 10) {return}
	good := fx.plans
	testing.expect(t, fam_reacquire(fx).reason == .None)
	fx.plans.child = fx.wrong_child
	failed := fam_rebuild(fx)
	fx.plans = good
	testing.expect(t, failed.reason == .Corrupt && fx.head.revision == 0)
	testing.expect(t, fam_reopen(t, fx))
	testing.expect(t, fx.head.link.phase == .Settled)
}

@(private="file")
fam_read_journal :: proc(fx: ^Fam_Fixture) -> []u8 {
	fd := posix.openat(fx.root, "0000000000000007/journal", {.RDWR})
	if fd < 0 {return nil}
	defer posix.close(fd)
	meta, ok := fd_metadata(i32(fd))
	if !ok {return nil}
	buf := make([]u8, int(meta.size))
	if _, got := transfer_all_checked(i32(fd), buf, 0, false, native_transfer); got != .None {delete(buf); return nil}
	return buf
}

@(private="file")
fam_write_journal :: proc(fx: ^Fam_Fixture, buf: []u8) -> bool {
	fd := posix.openat(fx.root, "0000000000000007/journal", {.RDWR})
	if fd < 0 {return false}
	defer posix.close(fd)
	_, written := transfer_all(i32(fd), buf, 0, true, native_transfer)
	return written
}

// Alter one record and rechain every later digest so only the semantic checks
// can notice. Modes name the altered field.
@(private="file")
fam_rechain :: proc(buf: []u8, frame: u64, mode: int) -> bool {
	if len(buf) < FAMILY_HEADER_BYTES+SEAL_BYTES+FAMILY_FRAME_BYTES {return false}
	count := u64(len(buf)-FAMILY_HEADER_BYTES-SEAL_BYTES) / FAMILY_FRAME_BYTES
	digest: Digest
	copy(digest[:], buf[256:288])
	for i in u64(0)..<count {
		off := FAMILY_HEADER_BYTES + int(i)*FAMILY_FRAME_BYTES
		rec, ok := read_family_body(buf[off+14:off+14+FAMILY_BODY_BYTES])
		if !ok {return false}
		if i+2 == frame {
			switch mode {
			case 1: rec.link.ordinal = 1
			case 2: rec.charged += 1
			case 3: rec.link.phase = .Consumed
			case 5: rec.parent.issued[0].attempt = 2
			}
		}
		body := write_family_body(rec)
		bytes, next, framed := encode_family_frame(body[:], digest)
		if !framed {return false}
		copy(buf[off:off+FAMILY_FRAME_BYTES], bytes[:])
		digest = next
	}
	seal, sealed := encode_family_seal(count+1, digest)
	if !sealed {return false}
	copy(buf[len(buf)-SEAL_BYTES:], seal[:])
	return true
}

@(test)
family_rejects_altered_links_records_and_bytes :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	if !fam_member(t, fx, .Parent, 1) {return}
	reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	key := fx.head.parent.active[0].key
	reason, status = fam_step(fx, 5, {op = .Reserve_Call, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	reason, status = fam_step(fx, 6, {op = .Start_Child, key = key})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	original := fam_read_journal(fx)
	if !testing.expect(t, original != nil && len(original) > FAMILY_HEADER_BYTES) {return}
	defer delete(original)
	work := make([]u8, len(original))
	defer delete(work)

	Case :: struct {frame: u64, mode: int, committed_rejects: bool}
	cases := [?]Case{{2, 1, true}, {3, 2, true}, {7, 3, true}, {2, 5, false}}
	for c in cases {
		copy(work, original)
		testing.expect(t, fam_rechain(work, c.frame, c.mode))
		testing.expect(t, fam_write_journal(fx, work))
		_, _, read := family_committed(i32(fx.root), 7)
		if c.committed_rejects {testing.expectf(t, read.reason == .Corrupt, "mode %d read %v", c.mode, read.reason)}
		testing.expect(t, fam_reacquire(fx).reason == .None)
		rebuilt := fam_rebuild(fx)
		testing.expectf(t, rebuilt.reason == .Corrupt, "mode %d rebuild %v", c.mode, rebuilt.reason)
	}
	// A flipped byte breaks the digest chain with no rechain.
	copy(work, original)
	work[FAMILY_HEADER_BYTES+100] = work[FAMILY_HEADER_BYTES+100] ~ 1
	testing.expect(t, fam_write_journal(fx, work))
	_, _, flipped := family_committed(i32(fx.root), 7)
	testing.expect(t, flipped.reason == .Corrupt)
	// An unknown version after a valid header digest is never reinterpreted.
	copy(work, original)
	put_le(work[8:10], 3)
	digest := hash_bytes(work[:256])
	copy(work[256:288], digest[:])
	testing.expect(t, fam_write_journal(fx, work))
	_, _, unknown := family_committed(i32(fx.root), 7)
	testing.expect(t, unknown.reason == .Unsupported)
	// The untouched bytes still rebuild exactly.
	testing.expect(t, fam_write_journal(fx, original))
	testing.expect(t, fam_reacquire(fx).reason == .None)
	testing.expect(t, fam_rebuild(fx).reason == .None)
	testing.expect(t, fx.head.link.phase == .Started && fx.head.revision == 7)
}

@(test)
family_unknown_publication_resolves_after_reopen :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	identity := fx.header.family.root.identity

	// An unknown initial selection reserves the ID and never reuses it.
	lost, _ := create_family_internal(&fx.owner, fx.token, fx.header, fx.plans, fx.head, nil, nil, fam_select_fail)
	testing.expect(t, lost.status.reason == .Unknown_Commit && lost.revision == 1 && fx.owner.poisoned)
	testing.expect(t, fam_reacquire(fx).reason == .None)
	missing, missing_status := resolve_family_initial(&fx.owner, fx.token, identity, lost.digest)
	testing.expect(t, missing == .Unresolved && missing_status.reason == .Incomplete)
	reuse, _ := create_family(&fx.owner, fx.token, fx.header, fx.plans, fx.head)
	testing.expect(t, reuse.status.reason == .Stale)
	posix.unlinkat(fx.root, "0000000000000007/pending", {})
	posix.unlinkat(fx.root, "0000000000000007", {.REMOVEDIR})

	landed, _ := create_family_internal(&fx.owner, fx.token, fx.header, fx.plans, fx.head, nil, nil, fam_select_after)
	testing.expect(t, landed.status.reason == .Unknown_Commit && fx.owner.poisoned)
	testing.expect(t, fam_reacquire(fx).reason == .None)
	selected, selected_status := resolve_family_initial(&fx.owner, fx.token, identity, landed.digest)
	testing.expect(t, selected == .Selected && selected_status.reason == .None)
	conflict, _ := resolve_family_initial(&fx.owner, fx.token, identity, Digest{0 = 1})
	testing.expect(t, conflict == .Conflict)
	if !fam_rebuild_ok(t, fx) {return}

	// An unknown append that did not select leaves the prefix and a pending file.
	if !fam_member(t, fx, .Parent, 1) {return}
	if !fam_unknown_append(t, fx, 4, fam_select_fail, .Not_Selected) {return}
	// The next committed append clears the abandoned candidate.
	reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
	testing.expect(t, reason == .None && status == .Prepared)
	// An unknown append that did select is found in the prefix on reopen.
	key := fx.head.parent.active[0].key
	if !fam_unknown_append_command(t, fx, 5, fam_select_after, .Selected, {op = .Reserve_Call, key = key}) {return}
	testing.expect(t, fx.head.link.phase == .Reserved)
	_, status = fam_step(fx, 6, {op = .Reserve_Call, key = key})
	testing.expect(t, status == .Stale)
}

@(private="file")
fam_rebuild_ok :: proc(t: ^testing.T, fx: ^Fam_Fixture) -> bool {
	return testing.expect(t, fam_rebuild(fx).reason == .None)
}

@(private="file")
fam_unknown_append :: proc(t: ^testing.T, fx: ^Fam_Fixture, now: u64, select_fn: Select_Fn, want: Resolution) -> bool {
	return fam_unknown_append_command(t, fx, now, select_fn, want, {op = .Parent, event = {op = .Reserve}})
}

@(private="file")
fam_unknown_append_command :: proc(t: ^testing.T, fx: ^Fam_Fixture, now: u64, select_fn: Select_Fn, want: Resolution, command: rs.Family_Command) -> bool {
	identity := fx.header.family.root.identity
	previous := fx.stamp
	d := rs.family_prepare(fx.head, fx.plans.parent, fx.plans.child, identity, fx.head.revision, {now_ms = now}, command, fx.scratch)
	if !testing.expect(t, d.status == .Prepared) {return false}
	res, _ := append_family_internal(&fx.owner, fx.token, fx.stamp, fx.head, fx.plans, {now_ms = now}, command, d.record, fx.scratch, nil, nil, select_fn)
	if !testing.expect(t, res.status.reason == .Unknown_Commit && fx.owner.poisoned) {return false}
	if !testing.expect(t, fam_reacquire(fx).reason == .None) {return false}
	outcome, status := resolve_family(&fx.owner, fx.token, identity, previous.revision, previous.digest, res.revision, res.digest)
	if !testing.expect(t, outcome == want && status.reason == .None) {return false}
	return fam_reopen(t, fx)
}

@(private="file")
fam_released :: proc(t: ^testing.T, status: Status, release: Release_Fixture, name: string) {
	testing.expectf(t, status.reason == .IO && status.revision == 0, "%s %d: %v", name, release.fail, status.reason)
	testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "%s %d: %d releases", name, release.fail, release.calls)
}

// A family rebuild installs no cursor over a close that failed.
@(test)
family_rebuild_installs_nothing_when_a_descriptor_does_not_close :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	reason, status := fam_step(fx, 1, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	key := fx.head.parent.active[0].key
	reason, status = fam_step(fx, 2, {op = .Parent, event = {op = .Dispatch, key = key}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}

	for fail in u8(1)..=3 {
		if !testing.expect(t, fam_reacquire(fx).reason == .None) {return}
		release := Release_Fixture{fail = fail}
		cursor := fx.owner.cursor
		fx.head.revision, fx.scratch.revision = 99, 99
		head, stamp, rebuilt := rebuild_family_through(&fx.owner, fx.token, fx.header, fx.plans, fx.head, fx.scratch, nil, nil, release_fixture, &release)
		fam_released(t, rebuilt, release, "rebuild")
		testing.expect(t, head == nil && stamp == (Stamp{}))
		testing.expect(t, fx.owner.cursor == cursor && fx.owner.workspace == nil && !fx.owner.poisoned && !fx.owner.recovery_required)
		testing.expect(t, fx.head.revision == 0 && fx.scratch.revision == 0)
	}

	// An earlier failure keeps its reason.
	changed := fx.header
	changed.pins.boot += 1
	family_bind_policy(&changed.family, changed.pins)
	release := Release_Fixture{fail = 3}
	_, _, mismatched := rebuild_family_through(&fx.owner, fx.token, changed, fx.plans, fx.head, fx.scratch, nil, nil, release_fixture, &release)
	testing.expect(t, mismatched.reason == .Identity_Mismatch && release.calls == 2)

	// A clean rebuild finds the open dispatch and stays fenced.
	if !fam_reopen(t, fx) {return}
	testing.expect(t, fx.owner.recovery_required && family_needs_recovery(fx.head))

	// A wrong generation closes nothing and leaves the live parent.
	release = {fail = 3}
	revision := fx.head.revision
	_, _, stale := rebuild_family_through(&fx.owner, fx.token + 1, fx.header, fx.plans, fx.head, fx.scratch, nil, nil, release_fixture, &release)
	testing.expect(t, stale.reason == .Ownership_Lost && release.calls == 0)
	testing.expect(t, fx.head.revision == revision && fx.owner.workspace == &fx.head.parent)
}

@(test)
family_snapshot_publishes_nothing_when_a_descriptor_does_not_close :: proc(t: ^testing.T) {
	for stage in ([6]Fixture_Stage{.Directory, .Open, .Metadata, .Shape, .Header, .Acquire}) {
		audit := Fixture_Root_Audit{fd = -1, refuse = stage}
		candidate := fam_build(t, CHILD_SINK, 6, context.allocator, &audit)
		testing.expect(t, candidate == nil)
		if candidate != nil {fam_cleanup(candidate, &audit)}
		testing.expect_value(t, audit.last, stage)
		fixture_check_root(t, audit, stage != .Directory && stage != .Open)
	}
	for at in 1..=10 {
		f := Fixture_Alloc{backing = context.allocator, fail_at = at}
		audit := Fixture_Root_Audit{fd = -1}
		candidate := fam_build(t, CHILD_SINK, 6, {fixture_allocate, &f}, &audit)
		testing.expect_value(t, candidate != nil, at == 10)
		if candidate != nil {
			fam_create(t, candidate)
			fam_cleanup(candidate, &audit)
		}
		testing.expect_value(t, f.calls, min(at, 9))
		testing.expect(t, f.live == 0 && f.bad == 0)
		fixture_check_root(t, audit, at > 1)
	}

	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	for durable in ([2]bool{false, true}) {
		fam_checked_snapshot(t, fx.root, 7, durable, .None, fx.header)
	}
	release := Release_Fixture{fail = 3}
	_, _, rejected := family_committed_releasing(i32(fx.root), 7, committed_reject_check, nil, nil, nil, false, release_fixture, &release)
	testing.expect(t, rejected.reason == .Ownership_Lost && release.calls == 2)

	// A singleton run still asks the caller to fall back.
	json := SINGLE_JSON
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 8, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
	binding := Binding{plan = plan, identity = h.identity}
	fixture_create_refusals(t, 1, &fx.owner, fx.token, fx.root, "0000000000000008", h, binding)
	work, made, ready := fixture_create(1, &fx.owner, fx.token, h, binding)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	defer if fx.owner.live {testing.expect_value(t, close(&fx.owner, fx.token).reason, Reason.None)}
	if !testing.expect(t, made.status.reason == .None) {return}
	fam_checked_snapshot(t, fx.root, 8, false, .Unsupported)
}

@(test)
family_resolution_holds_its_verdict_until_both_close :: proc(t: ^testing.T) {
	fx := fam_open(t, CHILD_SINK, 6)
	if fx == nil {return}
	defer fam_cleanup(fx)
	if !fam_create(t, fx) {return}
	identity := fx.header.family.root.identity
	first := fx.stamp
	reason, status := fam_step(fx, 1, {op = .Parent, event = {op = .Reserve}})
	if !testing.expect(t, reason == .None && status == .Prepared) {return}
	second := fx.stamp
	other := Digest{0 = 1}

	Query :: struct {previous_revision: u64, previous: Digest, proposed_revision: u64, proposed: Digest, want: Resolution}
	queries := [?]Query{
		{1, first.digest, 2, second.digest, .Selected},
		{1, other, 2, second.digest, .Conflict},
		{1, first.digest, 2, other, .Conflict},
		{2, second.digest, 3, other, .Not_Selected},
	}
	for fail in u8(1)..=3 {
		for proposed in ([2]Digest{first.digest, other}) {
			release := Release_Fixture{fail = fail}
			outcome, resolved := resolve_family_initial_through(&fx.owner, fx.token, identity, proposed, nil, nil, release_fixture, &release)
			testing.expect_value(t, outcome, Resolution.Unresolved)
			fam_released(t, resolved, release, "initial")
		}
		for q in queries {
			release := Release_Fixture{fail = fail}
			outcome, resolved := resolve_family_through(&fx.owner, fx.token, identity, q.previous_revision, q.previous, q.proposed_revision, q.proposed, nil, nil, release_fixture, &release)
			testing.expect_value(t, outcome, Resolution.Unresolved)
			fam_released(t, resolved, release, "append")
		}
	}
	testing.expect(t, !fx.owner.poisoned)

	selected, initial := resolve_family_initial(&fx.owner, fx.token, identity, first.digest)
	testing.expect(t, selected == .Selected && initial.reason == .None && initial.revision == 2)
	for q in queries {
		outcome, resolved := resolve_family(&fx.owner, fx.token, identity, q.previous_revision, q.previous, q.proposed_revision, q.proposed)
		testing.expectf(t, outcome == q.want && resolved.reason == .None && resolved.revision == 2, "%v: %v %v", q.want, outcome, resolved.reason)
	}

	// Earlier refusals keep their reason: foreign pins and a missing journal.
	outsider := identity
	outsider.policy[0] ~= 1
	release := Release_Fixture{fail = 3}
	_, mismatched := resolve_family_initial_through(&fx.owner, fx.token, outsider, first.digest, nil, nil, release_fixture, &release)
	testing.expect(t, mismatched.reason == .Identity_Mismatch && release.calls == 2)
	if !testing.expect(t, posix.unlinkat(fx.root, "0000000000000007/journal", {}) == .OK) {return}
	release = {fail = 3}
	_, missing := resolve_family_initial_through(&fx.owner, fx.token, identity, first.digest, nil, nil, release_fixture, &release)
	testing.expect(t, missing.reason == .Incomplete && release.calls == 1 && release.kinds[0])
}

// A family create releases the writer, the pin and the directory; an append also
// the source image. A failure after the selection keeps the same family, with no
// second child, and reaches owner close.
@(test)
family_late_close_failures_keep_the_family_and_reach_owner_close :: proc(t: ^testing.T) {
	for k in 2 ..= 4 {
		fx := fam_open(t, CHILD_SINK, 6)
		if fx == nil {return}
		defer fam_cleanup(fx)
		fault: Release_Count
		late_arm(&fx.owner, &fault, k if k <= 3 else 0)
		if !fam_create(t, fx) {return}
		testing.expect_value(t, fault.calls, 3)
		testing.expect_value(t, fx.owner.cleanup_failed, k <= 3)
		fx.owner.cleanup_failed = false

		late_arm(&fx.owner, &fault, k)
		reason, status := fam_step(fx, 4, {op = .Parent, event = {op = .Reserve}})
		if !testing.expect(t, reason == .None && status == .Prepared) {return}
		testing.expect(t, fault.calls == 4 && fx.owner.cleanup_failed)
		_, head, read := family_committed(i32(fx.root), 7)
		testing.expect(t, read.reason == .None && head.summary.revision == 2 && head.summary.digest == fx.stamp.digest)

		fx.owner.release_probe = {}
		testing.expect_value(t, close(&fx.owner, fx.token).reason, Reason.IO)
		fx.token = 0
		if !fam_reopen(t, fx) {return}
		testing.expect(t, fx.head.revision == 2 && fx.stamp.digest == head.summary.digest && fx.head.child.revision == 0 && !fx.owner.cleanup_failed)
	}
}
